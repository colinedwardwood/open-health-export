// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CompanionWire
import CoreDomain
import EnginePorts
import FileWriteKit
import Foundation
import MQTTCodec
import NetEgress
#if canImport(Network)
import Network
#endif
import SinkCompanion
import SinkMQTT
import TestSupport
import Testing
import WireFormat

@Test func endpointUsesSchemeDefaultPorts() throws {
    let mqtts = try StreamEndpoint.parse("mqtts://broker.example/", allowedHosts: ["broker.example"])
    #expect(mqtts.port == 8883)
    #expect(mqtts.usesTLS)
    let https = try StreamEndpoint.parse("https://ha.example/api", allowedHosts: ["ha.example"])
    #expect(https.port == 443)
    let explicit = try StreamEndpoint.parse("mqtts://broker.example:9999", allowedHosts: ["broker.example"])
    #expect(explicit.port == 9999)
    let insecure = try StreamEndpoint.parse(
        "mqtt://broker.example",
        allowedHosts: ["broker.example"],
        allowInsecure: true
    )
    #expect(insecure.port == 1883)
    #expect(!insecure.usesTLS)
}

@Test func endpointRefusesUnapprovedHostsAndSchemes() {
    #expect(throws: EgressError.notAllowlisted("evil.example")) {
        _ = try StreamEndpoint.parse("mqtts://evil.example", allowedHosts: ["broker.example"])
    }
    #expect(throws: EgressError.insecureHTTP) {
        _ = try StreamEndpoint.parse("mqtt://broker.example", allowedHosts: ["broker.example"])
    }
    #expect(throws: EgressError.forbiddenScheme("javascript")) {
        _ = try StreamEndpoint.parse("javascript://broker.example", allowedHosts: ["broker.example"])
    }
    #expect(throws: EgressError.credentialsInURL) {
        _ = try StreamEndpoint.parse("mqtts://user:pw@broker.example", allowedHosts: ["broker.example"])
    }
    #expect(throws: StreamError.badPort) {
        _ = try StreamEndpoint.parse("mqtts://broker.example:0", allowedHosts: ["broker.example"])
    }
}

@Test func mqttPublishesThroughTheByteStreamAdapter() async throws {
    let (file, batchID) = try writeStreamPayload(uuid: "00000000-0000-0000-0000-0000000000b1")
    let broker = LoopbackMQTTBroker()
    let destination = try MQTTDestination(
        urlString: "mqtts://broker.example:8883",
        allowedHosts: ["broker.example"],
        clientID: "c1",
        topic: "ohe/health"
    )
    let sink = MQTTSink(
        destination: destination,
        pipe: ByteStreamMQTTPipe(stream: LoopbackByteStream(mqtt: broker))
    )
    let receipt = try await sink.send(fileHandle: file.path, idempotencyKey: batchID)
    #expect(receipt.accepted == 1)
}

@Test func companionTransfersThroughTheByteStreamAdapter() async throws {
    let (file, batchID) = try writeStreamPayload(uuid: "00000000-0000-0000-0000-0000000000b2")
    let broker = LoopbackCompanionBroker()
    let sink = CompanionSink(
        pipe: ByteStreamCompanionPipe(stream: LoopbackByteStream(companion: broker)),
        installationID: "phone",
        chunkSize: 32
    )
    let receipt = try await sink.send(fileHandle: file.path, idempotencyKey: batchID)
    #expect(receipt.accepted == 1)
    #expect(await broker.storedDigest(batchID: batchID.rawValue) != nil)
}

@Test func bonjourServiceRejectsAnythingButThePairedCompanionType() throws {
    let service = try BonjourService(name: "Colin's Mac")
    #expect(service.type == "_ohx-recv._tcp")
    #expect(service.domain == "local.")
    #expect(throws: StreamError.badServiceName) {
        _ = try BonjourService(name: "")
    }
    #expect(throws: StreamError.badServiceName) {
        _ = try BonjourService(name: String(repeating: "a", count: 64))
    }
    #expect(throws: StreamError.badServiceName) {
        _ = try BonjourService(name: "Colin's Mac", type: "_http._tcp")
    }
}

@Test func discoveryOnlyMatchesTheExactPairedName() {
    let advertised = ["Colin's Mac", "colin's mac", "Colin's Mac (2)", "Attacker"]
    #expect(BonjourService.match(candidates: advertised, pairedName: "Colin's Mac") == "Colin's Mac")
    #expect(BonjourService.match(candidates: advertised, pairedName: "Colin's MacBook") == nil)
    #expect(BonjourService.match(candidates: [], pairedName: "Colin's Mac") == nil)
    #expect(BonjourService.match(candidates: ["colin's mac"], pairedName: "Colin's Mac") == nil)
}

@Test func pairingSecretBridgesToHandshakeMaterialWithoutLeaking() throws {
    let bytes = (0..<32).map { UInt8($0) }
    let secret = try PairingSecret(bytes: bytes)
    let psk = try CompanionPSK.preSharedKey(from: secret, identity: "phone-1A7B")
    #expect(psk.key == bytes)
    #expect(psk.identity == Array("phone-1A7B".utf8))
    #expect(String(describing: psk) == "PreSharedKey(redacted)")
    #expect(String(reflecting: psk) == "PreSharedKey(redacted)")
}

@Test func preSharedKeyRejectsEmptyMaterial() throws {
    let psk = try PreSharedKey(key: Array(repeating: 7, count: 32), identity: Array("phone".utf8))
    #expect(psk.key.count == 32)
    #expect(throws: StreamError.badPreSharedKey) {
        _ = try PreSharedKey(key: [], identity: Array("phone".utf8))
    }
    #expect(throws: StreamError.badPreSharedKey) {
        _ = try PreSharedKey(key: Array(repeating: 7, count: 32), identity: [])
    }
}

#if canImport(Network)
@Test func liveStreamToAClosedLoopbackPortFailsWithoutIdentity() async throws {
    let endpoint = try StreamEndpoint.parse(
        "mqtt://127.0.0.1:9",
        allowedHosts: ["127.0.0.1"],
        allowInsecure: true
    )
    let stream = NWByteStream(
        endpoint: endpoint,
        options: NWByteStream.Options(connectTimeout: .seconds(5), failFastOnWaiting: true)
    )
    let failure = await #expect(throws: StreamError.self) {
        try await stream.open()
    }
    // A refusal must arrive as a named transport failure, not as the timeout backstop.
    guard case .transport = failure else {
        Issue.record("expected a transport failure, got \(String(describing: failure))")
        return
    }
    #expect(await stream.identity() == nil)
    await stream.close()
}
#endif

/// R-21 / FIX-A07: the product ships copy that names a revoked Local Network grant and
/// says it is "different from the Mac being asleep or on another network". Nothing could
/// produce that outcome before this: a denial arrived as `serviceNotFound` and rendered
/// the unreachable copy, so the app told the user to wake a Mac that was never asleep.
@Test func transportFaultsNormalizeOntoClosedDestinationOutcomes() {
    #expect(TransportFault.normalize(StreamError.localNetworkDenied) == .localNetworkDenied)
    // The whole point of the case: it must not collapse back into unreachable.
    #expect(TransportFault.normalize(StreamError.localNetworkDenied) != .destinationUnreachable)
    for unreachable: StreamError in [.serviceNotFound, .closedByPeer, .connectTimeout, .readTimeout,
                                     .notOpen, .transport("refused")] {
        #expect(TransportFault.normalize(unreachable) == .destinationUnreachable)
    }
    #expect(TransportFault.normalize(StreamError.badPort) == .internalFault("badPort"))
    // A trust event and a SEC-15 stop are worse than unreachable and own their own paths.
    #expect(TransportFault.normalize(StreamError.pinMismatch) == nil)
    #expect(
        TransportFault.normalize(
            StreamError.addressClassViolation(host: "h", address: "1.2.3.4", addressClass: .publicUnicast)
        ) == nil
    )
    // Already-closed errors pass through rather than being swallowed.
    #expect(TransportFault.normalize(DestinationSendError.deviceLocked) == .deviceLocked)
    #expect(TransportFault.normalize(EgressError.transport("offline")) == .destinationUnreachable)
    #expect(TransportFault.normalize(EgressError.httpRetryAfter(status: 503, seconds: 10)) == nil)
    #expect(TransportFault.normalize(EgressError.httpStatus(503)) == nil)
    #expect(TransportFault.normalize(EgressError.httpStatus(401)) == nil)
    #expect(TransportFault.normalize(EgressError.pinMismatch) == nil)
    #expect(TransportFault.normalize(URLError(.cannotConnectToHost)) == .destinationUnreachable)
    #expect(TransportFault.normalize(URLError(.cancelled)) == nil)
}

/// `DeliveryExecutor` classifies `DestinationSendError` and nothing else, treating the
/// remainder as transient. An un-normalized denial would therefore be retried forever
/// against a permission that only the user can change in Settings.
@Test func companionPipeSurfacesLocalNetworkDenialRatherThanRetryingIt() async {
    let pipe = ByteStreamCompanionPipe(stream: RefusingByteStream(failure: .localNetworkDenied))
    await #expect(throws: DestinationSendError.localNetworkDenied) {
        try await pipe.send(Data([0x01]))
    }
    await #expect(throws: DestinationSendError.localNetworkDenied) {
        _ = try await pipe.receive(max: 16)
    }
    // The outcome the journal records has to be the distinct one, not the generic one.
    #expect(DestinationSendError.localNetworkDenied.errorClass == .localNetworkDenied)
}

/// A Mac that is genuinely absent must keep reporting absence. If both sides of the
/// distinction do not hold, the honesty claim is worth nothing.
@Test func anAbsentCompanionStillReportsUnreachable() async {
    let pipe = ByteStreamCompanionPipe(stream: RefusingByteStream(failure: .serviceNotFound))
    await #expect(throws: DestinationSendError.destinationUnreachable) {
        try await pipe.send(Data([0x01]))
    }
}

/// MQTT rides the same socket as the companion. Leaving this adapter raw made the exact
/// same transport failure closed for one destination and generic-transient for another.
@Test func mqttPipeNormalizesTheSharedTransportFailures() async {
    let pipe = ByteStreamMQTTPipe(stream: RefusingByteStream(failure: .connectTimeout))
    await #expect(throws: DestinationSendError.destinationUnreachable) {
        try await pipe.send(Data([0x10]))
    }
    await #expect(throws: DestinationSendError.destinationUnreachable) {
        _ = try await pipe.receive(max: 16)
    }
}

/// mDNS answers a browse under a denied grant with a policy error, not an empty result
/// set. Pinning the codes so a neighbouring DNS failure is not read as a denial.
@Test func onlyThePolicyDNSCodesCountAsDenial() {
    #expect(LocalNetworkDenial.isDenial(dnsCode: -65570)) // kDNSServiceErr_PolicyDenied
    #expect(LocalNetworkDenial.isDenial(dnsCode: -65571)) // kDNSServiceErr_NotPermitted
    #expect(!LocalNetworkDenial.isDenial(dnsCode: -65568)) // Timeout
    #expect(!LocalNetworkDenial.isDenial(dnsCode: -65538)) // NoSuchName
    #expect(!LocalNetworkDenial.isDenial(dnsCode: 0))
}

#if canImport(Network)
/// `EPERM` is a Local Network verdict only on a dial that needed the grant. Reading it as
/// one on public unicast would invent a permission problem out of an unrelated refusal.
@Test func permissionErrorsCountAsDenialOnlyOnLocalDials() {
    #expect(LocalNetworkDenial.isDenial(NWError.posix(.EPERM), needsLocalGrant: true))
    #expect(!LocalNetworkDenial.isDenial(NWError.posix(.EPERM), needsLocalGrant: false))
    #expect(!LocalNetworkDenial.isDenial(NWError.posix(.ECONNREFUSED), needsLocalGrant: true))
    // Browsing always needs the grant, so a policy code stands on its own.
    #expect(LocalNetworkDenial.isDenial(NWError.dns(-65570), needsLocalGrant: false))
}
#endif

private struct RefusingByteStream: ByteStream {
    let failure: StreamError

    func open() async throws { throw failure }
    func send(_ data: Data) async throws { throw failure }
    func receive(max: Int) async throws -> Data { throw failure }
    func close() async {}
    func identity() async -> TLSIdentity? { nil }
}

private func writeStreamPayload(uuid: String) throws -> (URL, BatchID) {
    let batchID = BatchID(rawValue: "0192f3c1-0000-0000-0000-0000000000b0")
    let data = try NativeWire.encode(
        samples: [heartSample(uuid)],
        tombstones: [],
        metric: MetricID(rawValue: "heartRate"),
        batchID: batchID,
        envelope: testEnvelope()
    )
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("ohe-stream-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("batch.ndjson")
    try FileWriteKit.writeAtomically(data, to: file)
    return (file, batchID)
}

/// SEC-30 / T-16: asserting the flag reads back, not just that the call was made. A
/// resource value that fails quietly would leave queued health payloads in every
/// iCloud and Finder backup while the code above looks correct.
@Test func backupExclusionIsSetOnTheDirectoryAndReadsBack() throws {
    #if canImport(Darwin)
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("ohe-backup-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let before = try directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
    #expect(before.isExcludedFromBackup != true)

    try FileWriteKit.excludeFromBackup(directory)

    let after = try directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
    #expect(after.isExcludedFromBackup == true)
    #endif
}

/// #211: a broker that closes the connection must fail the write, not kill the process
/// with SIGPIPE. Without SO_NOSIGPIPE this test takes the whole test run down.
@Test func aWriteToAPeerThatClosedFailsInsteadOfRaisingSIGPIPE() async throws {
    let (listener, port) = try #require(LoopbackListener.open())
    defer { close(listener) }
    let stream = POSIXByteStream(endpoint: try loopbackEndpoint(port))
    try await stream.open()
    // Accept and close with a zero linger, so the peer resets the connection at once.
    let peer = accept(listener, nil, nil)
    try #require(peer >= 0)
    var reset = linger(l_onoff: 1, l_linger: 0)
    _ = setsockopt(peer, SOL_SOCKET, SO_LINGER, &reset, socklen_t(MemoryLayout<linger>.size))
    close(peer)
    await #expect(throws: StreamError.self) {
        for _ in 0 ..< 20 {
            try await stream.send(Data(repeating: 0x30, count: 1024))
        }
    }
    await stream.close()
}

/// #257: once the peer hangs up, the next call on the stream opens a fresh connection
/// instead of failing on the dead one. The Mac companion drops the phone's connection
/// whenever its window closes or it sleeps; before this, every later delivery on that
/// stream failed until the app relaunched.
private func expectReconnectAfterThePeerHangsUp(_ makeStream: (UInt16) throws -> any ByteStream) async throws {
    let (listener, port) = try #require(LoopbackListener.open())
    defer { close(listener) }
    let stream = try makeStream(port)
    try await stream.open()
    let first = try #require(await acceptWithin(listener, seconds: acceptBudget))
    close(first)
    await #expect(throws: StreamError.self) { _ = try await stream.receive(max: 16) }
    try await stream.send(Data("again".utf8))
    let second = try #require(await acceptWithin(listener, seconds: acceptBudget), "no new connection after the peer hung up")
    defer { close(second) }
    var buffer = [UInt8](repeating: 0, count: 16)
    let n = recv(second, &buffer, buffer.count, 0)
    #expect(String(decoding: buffer.prefix(max(n, 0)), as: UTF8.self) == "again")
    await stream.close()
}

/// `accept` that gives up after `seconds` instead of blocking the test run. It waits on
/// a Dispatch thread: blocking a Swift concurrency thread in `poll` starves the pool on a
/// small CI runner, and the stream under test then can't dial at all.
/// #289: loaded iOS simulator runners have taken over 20 s to see a loopback connect
/// and over 5 s to finish a close, so these bounds leave room for that. Each is still
/// well short of the wait it rules out: a 40 s read or 50 s connect timeout, or a
/// lookup held until the test releases it.
private let acceptBudget: Int32 = 30
private let promptly: Duration = .seconds(20)

private func acceptWithin(_ listener: Int32, seconds: Int32) async -> Int32? {
    await withCheckedContinuation { continuation in
        DispatchQueue.global().async {
            var fds = [pollfd(fd: listener, events: Int16(POLLIN), revents: 0)]
            guard poll(&fds, 1, seconds * 1000) > 0 else { return continuation.resume(returning: nil) }
            let peer = accept(listener, nil, nil)
            continuation.resume(returning: peer >= 0 ? peer : nil)
        }
    }
}

private func loopbackEndpoint(_ port: UInt16) throws -> StreamEndpoint {
    try StreamEndpoint.parse("mqtt://127.0.0.1:\(port)", allowedHosts: ["127.0.0.1"], allowInsecure: true)
}

@Test func aPOSIXStreamReconnectsAfterThePeerHangsUp() async throws {
    try await expectReconnectAfterThePeerHangsUp { POSIXByteStream(endpoint: try loopbackEndpoint($0)) }
}

#if canImport(Network)
@Test func aNetworkStreamReconnectsAfterThePeerHangsUp() async throws {
    try await expectReconnectAfterThePeerHangsUp {
        NWByteStream(
            endpoint: try loopbackEndpoint($0),
            options: NWByteStream.Options(connectTimeout: .seconds(5), failFastOnWaiting: true)
        )
    }
}
#endif

#if canImport(Network)
/// Closing a stream while it is still opening ends that open at once, instead of leaving
/// it to the connect timeout. The listener accepts TCP but never answers the TLS
/// handshake, so the open stays in flight until `close()`.
@Test(.timeLimit(.minutes(2))) func closingANetworkStreamMidOpenEndsTheOpen() async throws {
    let (listener, port) = try #require(LoopbackListener.open())
    defer { close(listener) }
    let endpoint = try StreamEndpoint.parse("mqtts://127.0.0.1:\(port)", allowedHosts: ["127.0.0.1"])
    let stream = NWByteStream(endpoint: endpoint, options: NWByteStream.Options(connectTimeout: .seconds(50)))
    let opening = Task { try await stream.open() }
    let peer = try #require(await acceptWithin(listener, seconds: acceptBudget))
    defer { close(peer) }
    let started = ContinuousClock.now
    await stream.close()
    await #expect(throws: StreamError.self) { try await opening.value }
    #expect(ContinuousClock.now - started < promptly)
}
#endif

/// Two calls that open a stream at the same time share one connection, and both return.
/// A second dial used to replace the first: its caller then waited forever (Network) or
/// its descriptor leaked (POSIX).
private func expectConcurrentOpensShareOneConnection(_ makeStream: (UInt16) throws -> any ByteStream) async throws {
    let (listener, port) = try #require(LoopbackListener.open())
    defer { close(listener) }
    let stream = try makeStream(port)
    async let first: Void = stream.open()
    async let second: Void = stream.open()
    try await first
    try await second
    let peer = try #require(await acceptWithin(listener, seconds: acceptBudget))
    defer { close(peer) }
    #expect(await acceptWithin(listener, seconds: 1) == nil, "the stream dialled twice")
    await stream.close()
}

@Test(.timeLimit(.minutes(2))) func concurrentOpensOfAPOSIXStreamShareOneConnection() async throws {
    try await expectConcurrentOpensShareOneConnection { POSIXByteStream(endpoint: try loopbackEndpoint($0)) }
}

#if canImport(Network)
@Test(.timeLimit(.minutes(2))) func concurrentOpensOfANetworkStreamShareOneConnection() async throws {
    try await expectConcurrentOpensShareOneConnection {
        NWByteStream(
            endpoint: try loopbackEndpoint($0),
            options: NWByteStream.Options(connectTimeout: .seconds(5), failFastOnWaiting: true)
        )
    }
}

/// The peer's last bytes can arrive together with its close. They are returned, and the
/// next call opens a fresh connection instead of writing into the closed one.
@Test(.timeLimit(.minutes(2))) func aNetworkStreamReconnectsAfterTheLastBytesArriveWithTheClose() async throws {
    let (listener, port) = try #require(LoopbackListener.open())
    defer { close(listener) }
    let stream = NWByteStream(
        endpoint: try loopbackEndpoint(port),
        options: NWByteStream.Options(connectTimeout: .seconds(5), failFastOnWaiting: true)
    )
    try await stream.open()
    let first = try #require(await acceptWithin(listener, seconds: acceptBudget))
    _ = "bye".withCString { send(first, $0, 3, 0) }
    close(first)
    try await Task.sleep(for: .milliseconds(300))
    let last = try await stream.receive(max: 16)
    #expect(String(decoding: last, as: UTF8.self) == "bye")
    try await stream.send(Data("again".utf8))
    let second = try #require(await acceptWithin(listener, seconds: acceptBudget), "no new connection after the peer's last bytes")
    defer { close(second) }
    var buffer = [UInt8](repeating: 0, count: 16)
    let n = recv(second, &buffer, buffer.count, 0)
    #expect(String(decoding: buffer.prefix(max(n, 0)), as: UTF8.self) == "again")
    await stream.close()
}
#endif

/// Holds an open in address resolution until the test lets it go, so the test can
/// close the stream while that open is resolving. `started` says it has got there.
private final class HeldLoopbackResolver: AddressResolver, @unchecked Sendable {
    private let lock = NSLock()
    private var began = false
    private let gate = DispatchSemaphore(value: 0)
    var started: Bool { lock.withLock { began } }

    func release() { gate.signal() }

    func resolve(host: String) throws -> [String] {
        lock.withLock { began = true }
        // Long past every bound that relies on it (`promptly` is 20 s); the test
        // releases it as soon as it has checked the close.
        _ = gate.wait(timeout: .now() + 100)
        return ["127.0.0.1"]
    }
}

/// A stream closed while its open is still resolving the address ends that open at
/// once and keeps no connection: the caller gave it up.
private func expectCloseDuringResolutionKeepsNoConnection(
    _ makeStream: (StreamEndpoint, HeldLoopbackResolver) -> any ByteStream
) async throws {
    let (listener, port) = try #require(LoopbackListener.open())
    defer { close(listener) }
    var endpoint = try loopbackEndpoint(port)
    endpoint.addressPolicy = .requireLocal
    let resolver = HeldLoopbackResolver()
    let stream = makeStream(endpoint, resolver)
    let opening = Task { try await stream.open() }
    while !resolver.started { try await Task.sleep(for: .milliseconds(10)) }
    // The lookup is still held: the open must end on the close, not on the lookup.
    let closedAt = ContinuousClock.now
    await stream.close()
    await #expect(throws: StreamError.self) { try await opening.value }
    #expect(ContinuousClock.now - closedAt < promptly, "the open waited for its lookup")
    resolver.release()
    if let peer = await acceptWithin(listener, seconds: 1) {
        defer { close(peer) }
        var fds = [pollfd(fd: peer, events: Int16(POLLIN), revents: 0)]
        var byte: UInt8 = 0
        let closed = poll(&fds, 1, 2000) > 0 && recv(peer, &byte, 1, 0) == 0
        #expect(closed, "the stream kept a connection it was closed before making")
    }
}

@Test(.timeLimit(.minutes(2))) func closingAPOSIXStreamWhileItResolvesKeepsNoConnection() async throws {
    try await expectCloseDuringResolutionKeepsNoConnection {
        POSIXByteStream(endpoint: $0, resolver: $1)
    }
}

#if canImport(Network)
@Test(.timeLimit(.minutes(2))) func closingANetworkStreamWhileItResolvesKeepsNoConnection() async throws {
    try await expectCloseDuringResolutionKeepsNoConnection {
        NWByteStream(endpoint: $0, options: NWByteStream.Options(connectTimeout: .seconds(5)), resolver: $1)
    }
}

/// Records the Dispatch queue its lookup ran on, and answers with loopback.
private final class QueueRecordingResolver: AddressResolver, @unchecked Sendable {
    private let lock = NSLock()
    private var label: String?
    var queue: String? { lock.withLock { label } }

    func resolve(host: String) throws -> [String] {
        let current = String(cString: __dispatch_queue_get_label(nil))
        lock.withLock { label = current }
        return ["127.0.0.1"]
    }
}

/// #262: both streams resolve a local-only host on a Dispatch thread. The lookup blocks
/// for as long as DNS takes; on a Swift concurrency thread it stalls unrelated work.
private func expectResolutionOffTheConcurrencyPool(
    _ makeStream: (StreamEndpoint, QueueRecordingResolver) -> any ByteStream
) async throws {
    let (listener, port) = try #require(LoopbackListener.open())
    defer { close(listener) }
    var endpoint = try loopbackEndpoint(port)
    endpoint.addressPolicy = .requireLocal
    let resolver = QueueRecordingResolver()
    let stream = makeStream(endpoint, resolver)
    try await stream.open()
    if let peer = await acceptWithin(listener, seconds: acceptBudget) { close(peer) }
    await stream.close()
    let queue = try #require(resolver.queue)
    #expect(!queue.contains("cooperative"), "resolved on \(queue)")
}

/// #262: the async address check, which the Network stream and the HTTP transport use,
/// resolves on a Dispatch thread.
@Test func theAsyncAddressCheckResolvesOffTheConcurrencyPool() async throws {
    let resolver = QueueRecordingResolver()
    let address = try await ConnectTimeAddressGate.connectionAddress(
        host: "printer.local",
        policy: .requireLocal,
        resolver: resolver
    )
    #expect(address == "127.0.0.1")
    let queue = try #require(resolver.queue)
    #expect(!queue.contains("cooperative"), "resolved on \(queue)")
}

@Test func aPOSIXStreamResolvesOffTheConcurrencyPool() async throws {
    try await expectResolutionOffTheConcurrencyPool { POSIXByteStream(endpoint: $0, resolver: $1) }
}

@Test func aNetworkStreamResolvesOffTheConcurrencyPool() async throws {
    try await expectResolutionOffTheConcurrencyPool {
        NWByteStream(endpoint: $0, options: NWByteStream.Options(connectTimeout: .seconds(5)), resolver: $1)
    }
}

/// An open's connect timer belongs to that open. The first open here is closed early;
/// its timer, still running, must not cut the second open short.
@Test(.timeLimit(.minutes(2))) func anEarlierOpensTimerLeavesALaterOpenItsFullTime() async throws {
    let (listener, port) = try #require(LoopbackListener.open())
    defer { close(listener) }
    let endpoint = try StreamEndpoint.parse("mqtts://127.0.0.1:\(port)", allowedHosts: ["127.0.0.1"])
    let stream = NWByteStream(endpoint: endpoint, options: NWByteStream.Options(connectTimeout: .seconds(8)))
    let first = Task { try await stream.open() }
    let firstPeer = try #require(await acceptWithin(listener, seconds: acceptBudget))
    defer { close(firstPeer) }
    try await Task.sleep(for: .seconds(4))
    await stream.close()
    await #expect(throws: StreamError.self) { try await first.value }
    let started = ContinuousClock.now
    await #expect(throws: StreamError.self) { try await stream.open() }
    // Its own timer runs 8 s; the first open's had at most 4 s left.
    #expect(ContinuousClock.now - started >= .seconds(6), "the earlier open's timer ended this one")
}
#endif

#if canImport(Network)
/// A receive still waiting when the stream is closed ends then, even if the stream is
/// reopened and receiving again before the old connection's cancellation arrives.
@Test(.timeLimit(.minutes(2))) func aNetworkReceiveWaitingAcrossACloseAndReopenEnds() async throws {
    let (listener, port) = try #require(LoopbackListener.open())
    defer { close(listener) }
    let stream = NWByteStream(
        endpoint: try loopbackEndpoint(port),
        options: NWByteStream.Options(connectTimeout: .seconds(10), readTimeout: .seconds(40))
    )
    try await stream.open()
    let first = try #require(await acceptWithin(listener, seconds: acceptBudget))
    defer { close(first) }
    let stale = Task { try await stream.receive(max: 16) }
    try await Task.sleep(for: .milliseconds(200))
    let closedAt = ContinuousClock.now
    await stream.close()
    let fresh = Task { try await stream.receive(max: 16) }
    await #expect(throws: StreamError.self) { _ = try await stale.value }
    #expect(ContinuousClock.now - closedAt < promptly, "the closed stream's receive waited on")
    let second = try #require(await acceptWithin(listener, seconds: acceptBudget))
    defer { close(second) }
    _ = "fresh".withCString { send(second, $0, 5, 0) }
    let received = try await fresh.value
    #expect(String(decoding: received, as: UTF8.self) == "fresh")
    await stream.close()
}
#endif

/// A receive still waiting when its connection is closed ends at once and touches
/// nothing of the replacement: the descriptor isn't freed while the receive uses it, so
/// the new connection can't get its number, and the stale failure leaves it open.
@Test(.timeLimit(.minutes(2))) func aStaleReceiveLeavesThePOSIXStreamsNewConnectionAlone() async throws {
    let (listener, port) = try #require(LoopbackListener.open())
    defer { close(listener) }
    let stream = POSIXByteStream(endpoint: try loopbackEndpoint(port))
    try await stream.open()
    let first = try #require(await acceptWithin(listener, seconds: acceptBudget))
    defer { close(first) }
    let stale = Task { try await stream.receive(max: 16) }
    try await Task.sleep(for: .milliseconds(200))
    let closedAt = ContinuousClock.now
    await stream.close()
    try await stream.open()
    let second = try #require(await acceptWithin(listener, seconds: acceptBudget))
    defer { close(second) }
    _ = "fresh".withCString { send(second, $0, 5, 0) }
    await #expect(throws: StreamError.self) { _ = try await stale.value }
    #expect(ContinuousClock.now - closedAt < promptly)
    #expect(await acceptWithin(listener, seconds: 1) == nil, "the stale failure closed the new connection")
    let received = try await stream.receive(max: 16)
    #expect(String(decoding: received, as: UTF8.self) == "fresh")
    await stream.close()
}

/// A TCP-like stream whose peer hangs up after DISCONNECT, as a broker does: until the
/// stream is closed and opened again, every write fails. Packets go to a loopback broker.
private actor PeerClosingStream: ByteStream {
    private let inner = LoopbackByteStream(mqtt: LoopbackMQTTBroker())
    private let disconnectPacket = try! MQTTCodec.disconnect()
    private var isOpen = false
    private var peerClosed = false
    private(set) var opens = 0

    func open() async throws {
        if isOpen { return }
        isOpen = true
        peerClosed = false
        opens += 1
    }

    func send(_ data: Data) async throws {
        guard isOpen, !peerClosed else { throw StreamError.transport("send") }
        try await inner.send(data)
        if data == disconnectPacket { peerClosed = true }
    }

    func receive(max: Int) async throws -> Data {
        guard isOpen, !peerClosed else { throw StreamError.transport("recv") }
        return try await inner.receive(max: max)
    }

    func close() async { isOpen = false }

    func identity() async -> TLSIdentity? { nil }
}

/// #211: one MQTT sink delivers every batch of a run. The broker closes its side on
/// DISCONNECT, so the sink must open a new connection for the next batch; it used to
/// write to the dead socket, which failed as unreachable (and raised SIGPIPE before #250).
@Test func oneMQTTSinkDeliversConsecutiveBatchesOnFreshConnections() async throws {
    let stream = PeerClosingStream()
    let destination = try MQTTDestination(
        urlString: "mqtt://127.0.0.1:1883",
        allowedHosts: ["127.0.0.1"],
        allowInsecure: true,
        clientID: "ohe-two-batches",
        topic: "ohe/health"
    )
    let sink = MQTTSink(destination: destination, pipe: ByteStreamMQTTPipe(stream: stream))
    for _ in 0 ..< 2 {
        let (file, batchID) = try writeMQTTPayload()
        let receipt = try await sink.send(fileHandle: file.path, idempotencyKey: batchID)
        #expect(receipt.accepted == 1)
    }
    #expect(await stream.opens == 2)
}

/// Runs of different metrics can deliver to one MQTT destination at the same time. Each
/// delivery closes the connection when it ends, so they take turns: one delivery's close
/// must not cut off another's publish.
@Test(.timeLimit(.minutes(2))) func overlappingMQTTDeliveriesOnOneSinkTakeTurns() async throws {
    let stream = PeerClosingStream()
    let destination = try MQTTDestination(
        urlString: "mqtt://127.0.0.1:1883",
        allowedHosts: ["127.0.0.1"],
        allowInsecure: true,
        clientID: "ohe-overlapping",
        topic: "ohe/health"
    )
    let sink = MQTTSink(destination: destination, pipe: ByteStreamMQTTPipe(stream: stream))
    let batches = try (0 ..< 4).map { _ in try writeMQTTPayload() }
    let accepted = try await withThrowingTaskGroup(of: Int.self) { group in
        for (file, batchID) in batches {
            group.addTask { try await sink.send(fileHandle: file.path, idempotencyKey: batchID).accepted }
        }
        return try await group.reduce(0, +)
    }
    #expect(accepted == 4)
    #expect(await stream.opens == 4)
}

/// A delivery cancelled before its turn at the connection comes never publishes: the gate
/// checks for cancellation when the turn starts, whether or not the delivery had to wait.
@Test func aCancelledMQTTDeliveryPublishesNothingWhenItsTurnComes() async throws {
    let stream = PeerClosingStream()
    let destination = try MQTTDestination(
        urlString: "mqtt://127.0.0.1:1883",
        allowedHosts: ["127.0.0.1"],
        allowInsecure: true,
        clientID: "ohe-cancelled",
        topic: "ohe/health"
    )
    let sink = MQTTSink(destination: destination, pipe: ByteStreamMQTTPipe(stream: stream))
    let (file, batchID) = try writeMQTTPayload()
    let delivery = Task { try await sink.send(fileHandle: file.path, idempotencyKey: batchID) }
    delivery.cancel()
    await #expect(throws: CancellationError.self) { try await delivery.value }
    #expect(await stream.opens == 0)
    let (next, nextID) = try writeMQTTPayload()
    #expect(try await sink.send(fileHandle: next.path, idempotencyKey: nextID).accepted == 1)
}
