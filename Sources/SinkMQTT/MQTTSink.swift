// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain
import EnginePorts
import Foundation
import MQTTCodec
import NetEgress
import WireFormat

public protocol MQTTBytePipe: Sendable {
    func send(_ data: Data) async throws
    func receive(max: Int) async throws -> Data
    func identity() async -> TLSIdentity?
    /// Drops the connection and anything still queued on it, so the next send opens a
    /// fresh one.
    func close() async
}

public extension MQTTBytePipe {
    func identity() async -> TLSIdentity? { nil }
    func close() async {}
}

public struct MQTTDestination: Sendable {
    public var url: URL
    public var clientID: String
    public var topic: String
    public var qos: MQTTQoS
    public var username: String?
    public var password: String?
    /// PKCS#12 bytes for MQTTS client certificates. Not Secure Enclave material (SEC-68).
    public var clientPKCS12: Data?
    public var clientPKCS12Password: String?
    /// Used when `topic` is an AR-21 template (`{{exporterId|raw}}`, `{{batchId|raw}}`).
    public var exporterID: String?
    /// Home Assistant discovery and state after each batch. nil publishes the batch only.
    public var homeAssistant: HomeAssistantPublishing?

    public init(
        urlString: String,
        allowedHosts: Set<String>,
        allowInsecure: Bool = false,
        clientID: String,
        topic: String,
        qos: MQTTQoS = .atLeastOnce,
        lastWillEnabled: Bool = false,
        cleanSessionEnabled: Bool = true,
        username: String? = nil,
        password: String? = nil,
        clientPKCS12: Data? = nil,
        clientPKCS12Password: String? = nil,
        exporterID: String? = nil,
        homeAssistant: HomeAssistantPublishing? = nil
    ) throws {
        self.url = try EgressURL.parse(
            urlString,
            allowedHosts: allowedHosts,
            allowInsecureHTTP: allowInsecure
        )
        try MQTTTopic.validate(topic)
        if lastWillEnabled {
            // The app cannot keep an MQTT connection alive under the iOS background
            // model, so the wire contract deliberately has no meaningful LWT.
            throw MQTTError.lastWillUnsupported
        }
        if !cleanSessionEnabled {
            // ADR-0003: republish from the app queue. Broker-side session state is
            // an explicit exclusion, not a silent CleanSession=1 rewrite.
            throw MQTTError.persistentSessionUnsupported
        }
        self.clientID = clientID
        self.topic = topic
        self.qos = qos
        self.username = username
        self.password = password
        self.clientPKCS12 = clientPKCS12
        self.clientPKCS12Password = clientPKCS12Password
        self.exporterID = exporterID
        self.homeAssistant = homeAssistant
    }

    public static func qos(configurationValue: Int) throws -> MQTTQoS {
        try MQTTQoS(configurationValue: configurationValue)
    }

    public static func qos(configurationValue: UInt8) throws -> MQTTQoS {
        try MQTTQoS(configurationValue: configurationValue)
    }

    public func resolvedTopic(batchID: String) throws -> String {
        try MQTTTopicTemplate.render(
            topic,
            values: [
                "batchId": batchID,
                "idempotencyKey": batchID,
                "exporterId": exporterID ?? "",
            ]
        )
    }

    public var confirmsDelivery: Bool { qos != .atMostOnce }
}

public actor MQTTSession {
    private let pipe: any MQTTBytePipe
    private var inbound = Data()
    private var nextID: UInt16 = 1

    public init(pipe: any MQTTBytePipe) {
        self.pipe = pipe
    }

    public func connect(destination: MQTTDestination) async throws {
        let packet = try MQTTCodec.connect(
            clientID: destination.clientID,
            username: destination.username,
            password: destination.password
        )
        try await pipe.send(packet)
        let (kind, _, body, _) = try await readPacket()
        guard kind == .connack else { throw MQTTError.unexpectedPacket(kind.rawValue) }
        let code = try MQTTCodec.decodeConnack(body)
        if code != 0 { throw MQTTError.connack(code) }
    }

    public func publish(topic: String, payload: Data, qos: MQTTQoS, retain: Bool = false) async throws {
        if retain, !HADiscovery.retainAllowed(topic: topic, payload: payload) {
            throw MQTTError.retainForbidden
        }
        let id = nextPacketID()
        let packet = try MQTTCodec.publish(
            topic: topic,
            payload: payload,
            qos: qos,
            packetID: id,
            retain: retain
        )
        try await pipe.send(packet)
        if qos == .atLeastOnce {
            let (kind, _, body, _) = try await readPacket()
            guard kind == .puback else { throw MQTTError.unexpectedPacket(kind.rawValue) }
            let acked = try MQTTCodec.decodePuback(body)
            if acked != id { throw MQTTError.packetID }
        }
    }

    /// The broker closes its side on DISCONNECT, so the socket is closed here too: left
    /// open, the next delivery on the same sink wrote to a dead socket, which failed as
    /// unreachable, and before #250 killed the app with SIGPIPE (#211).
    public func disconnect() async throws {
        let failure: Error?
        do {
            try await pipe.send(try MQTTCodec.disconnect())
            failure = nil
        } catch {
            failure = error
        }
        await pipe.close()
        if let failure { throw failure }
    }

    private func nextPacketID() -> UInt16 {
        let id = nextID
        nextID = nextID == 65_535 ? 1 : nextID + 1
        if id == 0 { return nextPacketID() }
        return id
    }

    private func readPacket() async throws -> (MQTTPacketKind, UInt8, Data, Int) {
        while true {
            if inbound.count >= 2 {
                do {
                    let packet = try MQTTCodec.decode(inbound)
                    inbound.removeFirst(packet.consumed)
                    return (packet.kind, packet.flags, packet.body, packet.consumed)
                } catch MQTTError.truncated {
                    break
                }
            }
            let chunk = try await pipe.receive(max: 4096)
            if chunk.isEmpty { throw MQTTError.truncated }
            inbound.append(chunk)
        }
        while true {
            let chunk = try await pipe.receive(max: 4096)
            if chunk.isEmpty { throw MQTTError.truncated }
            inbound.append(chunk)
            do {
                let packet = try MQTTCodec.decode(inbound)
                inbound.removeFirst(packet.consumed)
                return (packet.kind, packet.flags, packet.body, packet.consumed)
            } catch MQTTError.truncated {
                continue
            }
        }
    }
}

/// Home Assistant discovery for an MQTT destination, with the clock that decides which
/// aggregate is current (`HAPublishPlan`). The clock is injected because this target reads
/// no ambient clock; carrying it here means a configuration can never be on without one.
public struct HomeAssistantPublishing: Sendable {
    public var configuration: HADiscoveryConfiguration
    public var now: @Sendable () -> Date

    public init(configuration: HADiscoveryConfiguration, now: @escaping @Sendable () -> Date) {
        self.configuration = configuration
        self.now = now
    }
}

/// One delivery at a time on a pipe. Runs of different metrics can overlap on one
/// destination, and each delivery closes the connection when it ends, so without this a
/// delivery could close a connection another one is still publishing on.
actor MQTTPipeGate {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        guard busy else {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    /// Hands the pipe straight to the next waiter, in arrival order.
    func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }

    func run<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        await acquire()
        do {
            // A delivery cancelled while it waited its turn must not publish when it gets it.
            try Task.checkCancellation()
            let result = try await body()
            release()
            return result
        } catch {
            release()
            throw error
        }
    }
}

/// The retained messages this sink has already published, by topic. A retained message
/// stays on the broker, so a run sends the Home Assistant device config and status once,
/// not after each of its batches: every one makes Home Assistant rediscover the device
/// (#258). Only acknowledged publishes count, so at QoS 0 they follow every batch. A sink
/// lasts one run, so a broker that lost its retained messages gets them again next run.
actor RetainedMessagesSent {
    private var payloads: [String: Data] = [:]

    func unsent(_ messages: [HAMessage]) -> [HAMessage] {
        messages.filter { !$0.retain || payloads[$0.topic] != $0.payload }
    }

    func record(_ message: HAMessage) {
        if message.retain { payloads[message.topic] = message.payload }
    }
}

public struct MQTTSink: DestinationSink, Sendable {
    public var destination: MQTTDestination
    public var pipe: any MQTTBytePipe
    public var meteredPolicy: MeteredNetworkPolicy
    public var pathConditions: NetworkPathConditions
    private let gate = MQTTPipeGate()
    private let retained = RetainedMessagesSent()

    public init(
        destination: MQTTDestination,
        pipe: any MQTTBytePipe,
        meteredPolicy: MeteredNetworkPolicy = .refuseMetered,
        pathConditions: NetworkPathConditions = .clear
    ) {
        self.destination = destination
        self.pipe = pipe
        self.meteredPolicy = meteredPolicy
        self.pathConditions = pathConditions
    }

    /// Home Assistant shows each sensor's state topic as today's value.
    public var showsCurrentDay: Bool { destination.homeAssistant != nil }

    public func send(fileHandle: String, idempotencyKey: BatchID) async throws -> DeliveryReceipt {
        try await gate.run { try await deliver(fileHandle: fileHandle, idempotencyKey: idempotencyKey) }
    }

    private func deliver(fileHandle: String, idempotencyKey: BatchID) async throws -> DeliveryReceipt {
        try MeteredNetworkGate.require(path: pathConditions, policy: meteredPolicy)
        let file = URL(fileURLWithPath: fileHandle)
        let payload = try Data(contentsOf: file)
        let count = NativeWire.countRecords(in: String(decoding: payload, as: UTF8.self))
        let homeAssistant = homeAssistantMessages(after: payload)
        let planned = destination.homeAssistant == nil || homeAssistant != nil
        let session = MQTTSession(pipe: pipe)
        do {
            try await session.connect(destination: destination)
            try await session.publish(
                topic: try destination.resolvedTopic(batchID: idempotencyKey.rawValue),
                payload: payload,
                qos: destination.qos,
                retain: false
            )
        } catch {
            // A failed delivery leaves the connection in an unknown state; the retry starts
            // on a fresh one.
            await pipe.close()
            throw error
        }
        // The batch is the delivery of record. Discovery and state are a projection of it,
        // so neither planning nor publishing them may fail a batch or turn it into a retry.
        // A failure is reported on the receipt instead, so today's state is sent again.
        do {
            try await publish(await retained.unsent(homeAssistant ?? []), on: session)
        } catch {
            // The session that just failed a publish is usually broken; its disconnect
            // failing is expected and says nothing new about the delivered batch. It
            // closes the connection either way.
            try? await session.disconnect()
            return receipt(batchID: idempotencyKey, count: count, currentDayShown: false)
        }
        try await session.disconnect()
        return receipt(batchID: idempotencyKey, count: count, currentDayShown: planned)
    }

    /// nil when Home Assistant publishing is on but its messages couldn't be planned.
    private func homeAssistantMessages(after payload: Data) -> [HAMessage]? {
        guard let publishing = destination.homeAssistant else { return [] }
        return try? HAPublishPlan.messages(
            afterBatch: payload,
            configuration: publishing.configuration,
            now: publishing.now()
        )
    }

    /// R-43: removes the Home Assistant device and the retained status from the broker.
    /// Does nothing when the destination has no discovery configuration. Not gated on a
    /// metered path: two empty messages are how an erasure the person asked for reaches
    /// the broker, and after the wipe there are no credentials left to retry with.
    public func removeHomeAssistantDevice() async throws {
        guard let configuration = destination.homeAssistant?.configuration else { return }
        // A removal cancelled at its deadline (Delete everything) must not publish later,
        // over a device the person may have set up again since. Cancelling closes the
        // connection, so a clear still queued on it is dropped rather than sent late.
        try await gate.run { try await clear(configuration) }
    }

    private func clear(_ configuration: HADiscoveryConfiguration) async throws {
        try await withTaskCancellationHandler {
            let session = MQTTSession(pipe: pipe)
            try await session.connect(destination: destination)
            try Task.checkCancellation()
            try await publish(try HAPublishPlan.removal(configuration: configuration), on: session)
            try await session.disconnect()
        } onCancel: { [pipe] in
            Task { await pipe.close() }
        }
    }

    private func publish(_ messages: [HAMessage], on session: MQTTSession) async throws {
        for message in messages {
            // A removal cancelled at its deadline stops here, even mid-way through.
            try Task.checkCancellation()
            try await session.publish(
                topic: message.topic,
                payload: message.payload,
                qos: destination.qos,
                retain: message.retain
            )
            // At QoS 0 a publish only says the bytes were written, so a dropped config is
            // sent again with the next batch instead of being skipped for the whole run.
            if destination.confirmsDelivery { await retained.record(message) }
        }
    }

    private func receipt(batchID idempotencyKey: BatchID, count: Int, currentDayShown: Bool) -> DeliveryReceipt {
        if destination.qos == .atMostOnce {
            // Nothing at QoS 0 is confirmed, so today is never recorded as shown and each
            // run sends it again: a lost packet can't leave Home Assistant stale.
            return DeliveryReceipt(
                batchID: idempotencyKey, accepted: 0, statusOnly: false, unconfirmed: count,
                currentDayShown: false
            )
        }
        return DeliveryReceipt(
            batchID: idempotencyKey, accepted: count, statusOnly: false, currentDayShown: currentDayShown
        )
    }

    /// Host, port and TLS taken from the already-allowlisted destination URL.
    public static func streamEndpoint(for destination: MQTTDestination) throws -> StreamEndpoint {
        guard let host = destination.url.host, !host.isEmpty else { throw EgressError.invalidURL }
        let scheme = destination.url.scheme?.lowercased() ?? ""
        let usesTLS = scheme == "mqtts"
        let fallback: UInt16 = usesTLS ? 8883 : 1883
        let port: UInt16
        if let explicit = destination.url.port {
            guard let narrowed = UInt16(exactly: explicit), narrowed != 0 else { throw StreamError.badPort }
            port = narrowed
        } else {
            port = fallback
        }
        return try StreamEndpoint(host: host, port: port, usesTLS: usesTLS)
    }
}

extension MQTTSink {
    /// Dials with `NetEgress`'s byte stream. A pin is the trust decision for `mqtts`
    /// (self-signed home brokers). Plaintext `mqtt` uses POSIX TCP so Linux CI can
    /// reach a real Mosquitto; TLS remains Darwin-only.
    /// `capturesUntrustedIdentity` is for the first setup probe only: it lets the TLS
    /// handshake finish with a self-signed broker so its fingerprint can be shown, and
    /// the stream then refuses to send anything (#66).
    public static func overNetwork(
        destination: MQTTDestination,
        pin: PinRecord?,
        capturesUntrustedIdentity: Bool = false
    ) throws -> MQTTSink {
        let endpoint = try streamEndpoint(for: destination)
        if endpoint.usesTLS {
            #if canImport(Network)
            var clientIdentity: TLSClientIdentity?
            if let pkcs12 = destination.clientPKCS12 {
                clientIdentity = try TLSClientIdentity(
                    pkcs12: pkcs12,
                    password: destination.clientPKCS12Password ?? ""
                )
            }
            let stream = NWByteStream(
                endpoint: endpoint,
                options: NWByteStream.Options(
                    pin: pin,
                    failFastOnWaiting: true,
                    clientIdentity: clientIdentity,
                    capturesUntrustedIdentity: capturesUntrustedIdentity
                )
            )
            return MQTTSink(destination: destination, pipe: ByteStreamMQTTPipe(stream: stream))
            #else
            throw StreamError.unsupportedPlatform
            #endif
        }
        if destination.clientPKCS12 != nil {
            throw StreamError.unsupportedPlatform
        }
        return MQTTSink(
            destination: destination,
            pipe: ByteStreamMQTTPipe(stream: POSIXByteStream(endpoint: endpoint))
        )
    }
}
