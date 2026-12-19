// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

#if canImport(Network)
import CoreDomain
import Foundation
import Network
import Security

/// Written to by the TLS verify block, which runs on a dispatch queue and not on the actor.
final class TLSObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TLSIdentity?

    var current: TLSIdentity? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ identity: TLSIdentity) {
        lock.lock()
        value = identity
        lock.unlock()
    }
}

/// The only socket in the package. TLS pinning is enforced inside the handshake's verify block,
/// so a mismatched pin fails the connection before any application byte is written.
public actor NWByteStream: ByteStream {
    public struct Options: Sendable {
        public var pin: PinRecord?
        public var requireTLS13: Bool
        public var connectTimeout: Duration
        /// Bounds every read. Without it a peer that accepts our bytes and answers
        /// nothing parks the export forever, which R-21 has no outcome for.
        public var readTimeout: Duration
        /// A refused or unroutable destination sits in `.waiting` and retries rather than
        /// failing. Set this for the R-31 destination test, where the user holds a spinner.
        public var failFastOnWaiting: Bool
        /// Set for the Mac companion: pairing PSK, no certificates involved.
        public var preSharedKey: PreSharedKey?
        /// Optional PKCS#12 client certificate for brokers that require mTLS. Not SE-backed.
        public var clientIdentity: TLSClientIdentity?
        /// #66: finish a handshake with an untrusted certificate only so its identity can
        /// be shown for confirmation. Such a stream refuses to send any bytes.
        public var capturesUntrustedIdentity: Bool

        public init(
            pin: PinRecord? = nil,
            requireTLS13: Bool = false,
            connectTimeout: Duration = .seconds(10),
            readTimeout: Duration = .seconds(15),
            failFastOnWaiting: Bool = false,
            preSharedKey: PreSharedKey? = nil,
            clientIdentity: TLSClientIdentity? = nil,
            capturesUntrustedIdentity: Bool = false
        ) {
            self.pin = pin
            self.requireTLS13 = requireTLS13
            self.connectTimeout = connectTimeout
            self.readTimeout = readTimeout
            self.failFastOnWaiting = failFastOnWaiting
            self.preSharedKey = preSharedKey
            self.clientIdentity = clientIdentity
            self.capturesUntrustedIdentity = capturesUntrustedIdentity
        }
    }

    private enum Target: Sendable {
        case hostPort(StreamEndpoint)
        case bonjour(BonjourService)
    }

    private let target: Target
    private let options: Options
    private let resolver: any AddressResolver
    private let queue: DispatchQueue
    private let observation = TLSObservation()
    private var connection: NWConnection?
    private var openContinuation: CheckedContinuation<Void, Error>?
    private var receiveContinuation: CheckedContinuation<Data, Error>?
    private var receiveToken = 0
    private var sendContinuation: CheckedContinuation<Void, Error>?
    /// Bumped by each `open()`, so a callback from a connection replaced since then can be
    /// told apart from the current one's. A counter, not the connection's identity: a freed
    /// connection's address can be reused by the next one.
    private var generation = 0
    /// Callers waiting on the open in flight; empty when none is.
    private var openWaiters: [CheckedContinuation<Void, Error>] = []
    /// Counts `close()` calls, so an open that a close overtook doesn't dial.
    private var closes = 0
    private var sendToken = 0
    private var isReady = false
    private var resolvedAddress: String?
    private var lastWaitingError: StreamError?

    public init(
        endpoint: StreamEndpoint,
        options: Options = Options(),
        resolver: any AddressResolver = SystemAddressResolver()
    ) {
        self.target = .hostPort(endpoint)
        self.options = options
        self.resolver = resolver
        self.queue = DispatchQueue(label: IdentifierRoot.qualified("egress.\(endpoint.host)"))
    }

    /// Dials the paired Mac companion by service name; the phone never listens (R-34).
    public init(service: BonjourService, options: Options) {
        self.target = .bonjour(service)
        self.options = options
        self.resolver = SystemAddressResolver()
        self.queue = DispatchQueue(label: IdentifierRoot.qualified("egress.\(service.name)"))
    }

    private func recordedHost() -> String {
        switch target {
        case .hostPort(let endpoint):
            endpoint.host
        case .bonjour(let service):
            service.name
        }
    }

    public func identity() async -> TLSIdentity? {
        guard let observed = observation.current else { return nil }
        guard let resolvedAddress else { return observed }
        var merged = observed
        merged.resolvedAddress = resolvedAddress
        merged.addressClass = AddressClassifying.classify(resolvedAddress)
        return merged
    }

    public func open() async throws {
        if isReady { return }
        // Callers that arrive while an open is in flight share it: a second dial would
        // replace the first connection and leave its caller waiting on nothing.
        if openWaiters.isEmpty {
            // Read here, not in the task: a `close()` before the task starts still counts.
            let closedBefore = closes
            Task {
                let result: Result<Void, Error>
                do {
                    try await connect(closedBefore: closedBefore)
                    result = .success(())
                } catch {
                    result = .failure(error)
                }
                // A close since then has already failed these callers.
                if closes == closedBefore { resumeOpenWaiters(with: result) }
            }
        }
        try await withCheckedThrowingContinuation { openWaiters.append($0) }
    }

    /// Ends every caller waiting on the open in flight, so the next `open()` starts afresh.
    private func resumeOpenWaiters(with result: Result<Void, Error>) {
        let waiters = openWaiters
        openWaiters = []
        for waiter in waiters { waiter.resume(with: result) }
    }

    private func connect(closedBefore: Int) async throws {
        switch target {
        case .hostPort(let endpoint):
            EgressAttemptLog.record(kind: .byteStream, host: endpoint.host)
        case .bonjour(let service):
            EgressAttemptLog.record(kind: .byteStream, host: service.name)
        }
        let connection: NWConnection
        switch target {
        case .hostPort(let endpoint):
            guard let port = NWEndpoint.Port(rawValue: endpoint.port) else { throw StreamError.badPort }
            let resolver = self.resolver
            let connectionHost = try await Task.detached {
                try ConnectTimeAddressGate.connectionAddress(
                    host: endpoint.host,
                    policy: endpoint.addressPolicy,
                    resolver: resolver
                )
            }.value
            connection = NWConnection(
                // For local-only policy this is numeric, binding the checked resolution to
                // the connection and eliminating a second, rebindable DNS lookup.
                host: NWEndpoint.Host(connectionHost),
                port: port,
                using: parameters()
            )
        case .bonjour(let service):
            connection = NWConnection(
                to: .service(name: service.name, type: service.type, domain: service.domain, interface: nil),
                using: parameters()
            )
        }
        // Closed while resolving: the caller gave this open up, so nothing is dialled.
        guard closes == closedBefore else { throw StreamError.closedByPeer }
        lastWaitingError = nil
        self.connection = connection
        generation += 1
        let opened = generation
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            openContinuation = continuation
            let id = opened
            connection.stateUpdateHandler = { [weak self] state in
                Task { await self?.handle(state: state, of: id) }
            }
            connection.start(queue: queue)
            armConnectTimeout(of: id)
        }
        // The connection can fail or be closed between becoming ready and this resuming.
        guard isCurrent(opened) else { throw StreamError.closedByPeer }
        isReady = true
        resolvedAddress = remoteAddress(of: connection)
    }

    public func send(_ data: Data) async throws {
        try await open()
        if options.capturesUntrustedIdentity, options.pin == nil,
           let observed = observation.current, !observed.isSystemTrusted
        {
            throw StreamError.untrustedCertificate
        }
        EgressAttemptLog.record(kind: .byteStream, host: recordedHost(), bytes: data.count)
        guard let connection else { throw StreamError.notOpen }
        sendToken += 1
        let token = sendToken
        let id = generation
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            sendContinuation = continuation
            connection.send(content: data, completion: .contentProcessed { [weak self] error in
                Task { await self?.finishSend(token: token, of: id, error: error) }
            })
            armSendTimeout(token: token, of: id)
        }
    }

    public func receive(max: Int) async throws -> Data {
        try await open()
        guard let connection else { throw StreamError.notOpen }
        receiveToken += 1
        let token = receiveToken
        let id = generation
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            receiveContinuation = continuation
            connection.receive(minimumIncompleteLength: 1, maximumLength: max) { [weak self] data, _, isComplete, error in
                Task {
                    await self?.finishReceive(
                        token: token,
                        of: id,
                        data: data,
                        isComplete: isComplete,
                        error: error
                    )
                }
            }
            armReadTimeout(token: token, of: id)
        }
    }

    public func close() async {
        closes += 1
        // Callers waiting on an open end now, not when its address lookup returns.
        resumeOpenWaiters(with: .failure(StreamError.closedByPeer))
        drop()
    }

    /// Forgets the connection, so the next call opens a fresh one. A connection that
    /// failed, timed out or was closed by the peer can't carry anything again; keeping it
    /// made every later delivery on this stream fail until the app relaunched (#257).
    private func drop() {
        // An open still in flight ends here: the cancelled connection's own state change
        // is ignored once it is no longer current, so nothing else would resume it.
        finishOpen(StreamError.closedByPeer)
        // So do a send and a receive still waiting: the cancelled connection's callbacks
        // can arrive after a new call has taken their slot, and would then be ignored.
        if let send = sendContinuation {
            sendContinuation = nil
            send.resume(throwing: StreamError.closedByPeer)
        }
        if let receive = receiveContinuation {
            receiveContinuation = nil
            receive.resume(throwing: StreamError.closedByPeer)
        }
        connection?.cancel()
        connection = nil
        isReady = false
    }

    /// Only the current connection's states count: a replaced connection's late
    /// `.cancelled` would otherwise fail the open of the one that replaced it.
    private func handle(state: NWConnection.State, of id: Int) {
        guard isCurrent(id) else { return }
        switch state {
        case .ready:
            finishOpen(nil)
        case .failed(let error):
            finishOpen(classify(error))
            drop()
        case .cancelled:
            finishOpen(StreamError.closedByPeer)
            drop()
        case .waiting(let error):
            lastWaitingError = classify(error)
            if options.failFastOnWaiting {
                finishOpen(lastWaitingError)
                drop()
            }
        case .setup, .preparing:
            break
        @unknown default:
            break
        }
    }

    /// A send or receive failed on `id`. One replaced since then is left alone.
    private func dropIfCurrent(_ id: Int) {
        if isCurrent(id) { drop() }
    }

    private func isCurrent(_ id: Int) -> Bool {
        connection != nil && id == generation
    }

    /// A TLS failure after we saw an identity that does not satisfy the pin is a pin change,
    /// not a generic transport error — the two carry different user consequences (R-31/R-40).
    private func classify(_ error: NWError) -> StreamError {
        if let pin = options.pin, let observed = observation.current {
            do {
                try PinGate.requireMatch(observed: observed, stored: pin)
            } catch {
                return StreamError.pinMismatch
            }
        }
        if options.pin == nil, !options.capturesUntrustedIdentity,
           let observed = observation.current, !observed.isSystemTrusted
        {
            return StreamError.untrustedCertificate
        }
        if LocalNetworkDenial.isDenial(error, needsLocalGrant: dialNeedsLocalNetworkGrant) {
            return StreamError.localNetworkDenied
        }
        return StreamError.transport(String(describing: error))
    }

    /// Only a dial that needs the Local Network grant can be refused for want of it. A
    /// companion is always local; a host/port endpoint is local when it was approved as such.
    private var dialNeedsLocalNetworkGrant: Bool {
        switch target {
        case .bonjour:
            true
        case .hostPort(let endpoint):
            endpoint.addressPolicy == .requireLocal
        }
    }

    private func finishOpen(_ error: Error?) {
        guard let continuation = openContinuation else { return }
        openContinuation = nil
        if let error {
            continuation.resume(throwing: error)
        } else {
            continuation.resume()
        }
    }

    private func finishSend(token: Int, of id: Int, error: NWError?) {
        guard token == sendToken, let continuation = sendContinuation else { return }
        sendContinuation = nil
        if let error {
            continuation.resume(throwing: classify(error))
            dropIfCurrent(id)
        } else {
            continuation.resume()
        }
    }

    /// A broker that completes the handshake and then refuses us — an mTLS listener we
    /// have no client certificate for — never acknowledges the write at all.
    private func armSendTimeout(token: Int, of id: Int) {
        let timeout = options.readTimeout
        Task { [weak self] in
            try? await Task.sleep(for: timeout)
            await self?.timeoutSend(token: token, of: id)
        }
    }

    private func timeoutSend(token: Int, of id: Int) {
        guard isCurrent(id), token == sendToken, let continuation = sendContinuation else { return }
        sendContinuation = nil
        continuation.resume(throwing: StreamError.readTimeout)
        drop()
    }

    private func finishReceive(
        token: Int,
        of id: Int,
        data: Data?,
        isComplete: Bool,
        error: NWError?
    ) {
        guard token == receiveToken, let continuation = receiveContinuation else { return }
        receiveContinuation = nil
        if let error {
            continuation.resume(throwing: classify(error))
            dropIfCurrent(id)
            return
        }
        if let data, !data.isEmpty {
            continuation.resume(returning: data)
            // The peer's last bytes can arrive with its close: they still count, but the
            // connection is spent, so the next call opens a fresh one.
            if isComplete { dropIfCurrent(id) }
            return
        }
        if isComplete {
            continuation.resume(throwing: StreamError.closedByPeer)
            dropIfCurrent(id)
            return
        }
        continuation.resume(returning: Data())
    }

    private func armReadTimeout(token: Int, of id: Int) {
        let timeout = options.readTimeout
        Task { [weak self] in
            try? await Task.sleep(for: timeout)
            await self?.timeoutReceive(token: token, of: id)
        }
    }

    /// A silent peer is a delivery failure, not a hang. Cancelling the connection also
    /// releases the pending `receive` callback so the next attempt starts clean.
    private func timeoutReceive(token: Int, of id: Int) {
        guard isCurrent(id), token == receiveToken, let continuation = receiveContinuation else { return }
        receiveContinuation = nil
        continuation.resume(throwing: StreamError.readTimeout)
        drop()
    }

    private func armConnectTimeout(of id: Int) {
        let timeout = options.connectTimeout
        Task { [weak self] in
            try? await Task.sleep(for: timeout)
            await self?.timeoutIfStillOpening(id)
        }
    }

    /// Prefer the reason the connection was stuck waiting over a bare timeout: "connection
    /// refused" is actionable, "timed out" is not.
    /// Only `id`'s own open: an earlier open's timer must not cut a later one short.
    private func timeoutIfStillOpening(_ id: Int) {
        guard isCurrent(id), openContinuation != nil else { return }
        finishOpen(lastWaitingError ?? StreamError.connectTimeout)
        drop()
    }

    private func remoteAddress(of connection: NWConnection) -> String? {
        guard case .hostPort(let host, _) = connection.currentPath?.remoteEndpoint else { return nil }
        switch host {
        case .ipv4(let address):
            return "\(address)".split(separator: "%").first.map(String.init)
        case .ipv6(let address):
            return "\(address)".split(separator: "%").first.map(String.init)
        case .name(let name, _):
            return name
        @unknown default:
            return nil
        }
    }

    private func parameters() -> NWParameters {
        let host: String
        switch target {
        case .hostPort(let endpoint):
            guard endpoint.usesTLS else { return NWParameters.tcp }
            host = endpoint.host
        case .bonjour(let service):
            host = service.name
        }
        if let psk = options.preSharedKey {
            let parameters = TLSParameters.preSharedKey(psk)
            parameters.includePeerToPeer = true
            return parameters
        }
        let tls = NWProtocolTLS.Options()
        let security = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(
            security,
            options.requireTLS13 ? .TLSv13 : .TLSv12
        )
        sec_protocol_options_set_tls_server_name(security, host)
        if let clientIdentity = options.clientIdentity,
           let local = try? clientIdentity.makeSecIdentity()
        {
            sec_protocol_options_set_local_identity(security, local)
        }
        let observation = self.observation
        let pin = options.pin
        let capturesUntrusted = options.capturesUntrustedIdentity
        sec_protocol_options_set_verify_block(security, { metadata, trustRef, complete in
            let trust = sec_trust_copy_ref(trustRef).takeRetainedValue()
            guard
                var identity = TLSIdentity.fromServerTrust(trust, host: host)
            else {
                complete(false)
                return
            }
            identity.tlsVersion = Self.versionName(
                sec_protocol_metadata_get_negotiated_tls_protocol_version(metadata)
            )
            identity.cipherSuite = String(
                format: "0x%04X",
                sec_protocol_metadata_get_negotiated_tls_ciphersuite(metadata).rawValue
            )
            observation.set(identity)
            if let pin {
                do {
                    try PinGate.requireMatch(observed: identity, stored: pin)
                    // A matching pin is the trust decision (R-31). Home MQTTS brokers
                    // are often self-signed; the system trust store must not override TOFU.
                    complete(true)
                } catch {
                    complete(false)
                }
                return
            }
            // #66: with no pin, only a chain the system trusts may carry data. A
            // self-signed home broker is captured for confirmation and nothing more.
            complete(identity.isSystemTrusted || capturesUntrusted)
        }, queue)
        return NWParameters(tls: tls)
    }

    private static func versionName(_ version: tls_protocol_version_t) -> String {
        switch version {
        case .TLSv12: return "TLS1.2"
        case .TLSv13: return "TLS1.3"
        case .DTLSv12: return "DTLS1.2"
        default: return "unknown"
        }
    }
}
#endif
