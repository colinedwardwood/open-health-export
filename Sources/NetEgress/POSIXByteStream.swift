// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Plaintext TCP stream for Linux Mosquitto (R-90) and other non-TLS dials.
/// TLS stays on `NWByteStream` (Darwin). A pin is ignored here because there is no handshake.
/// Blocking `connect`/`send`/`recv` run on a libdispatch queue so they cannot stall Swift's
/// cooperative thread pool (Linux CI `swift test` otherwise deadlocks).
public actor POSIXByteStream: ByteStream {
    private let endpoint: StreamEndpoint
    private let resolver: any AddressResolver
    private var fd: Int32 = -1
    /// Bumped by each successful `open()`. A descriptor number is reused by the OS once it
    /// is closed, so a late failure from a replaced connection is recognised by this
    /// instead.
    private var generation = 0
    /// Sends and receives still running on each descriptor. A descriptor is only closed
    /// once none are: closing it under them would free its number for the next socket,
    /// and a blocked call would then read or write that one. `close()` shuts such a
    /// descriptor down instead, which wakes the calls, and the last one to finish closes it.
    private var inFlight: [Int32: Int] = [:]
    private var retiring: Set<Int32> = []
    /// Callers waiting on the open in flight; empty when none is.
    private var openWaiters: [CheckedContinuation<Void, Error>] = []
    /// Counts `close()` calls, so a dial that finishes after one is discarded.
    private var closes = 0

    public init(endpoint: StreamEndpoint, resolver: any AddressResolver = SystemAddressResolver()) {
        self.endpoint = endpoint
        self.resolver = resolver
    }

    public func identity() async -> TLSIdentity? { nil }

    public func open() async throws {
        if fd >= 0 { return }
        // Callers that arrive while a dial is in flight share it: a second dial would
        // overwrite the first descriptor and leak it.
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
        EgressAttemptLog.record(kind: .byteStream, host: endpoint.host)
        if endpoint.usesTLS { throw StreamError.unsupportedPlatform }
        let host = endpoint.host
        let port = endpoint.port
        let policy = endpoint.addressPolicy
        let resolver = self.resolver
        let socket = try await Self.offPool {
            let address = try ConnectTimeAddressGate.connectionAddress(
                host: host,
                policy: policy,
                resolver: resolver
            )
            return try Self.connect(host: address, port: port, numericHost: policy == .requireLocal)
        }
        // Closed while dialling: the caller gave this connection up, so it isn't kept.
        guard closes == closedBefore else {
            DarwinOrGlibc.closeSocket(socket)
            throw StreamError.closedByPeer
        }
        fd = socket
        generation += 1
    }

    public func send(_ data: Data) async throws {
        try await open()
        EgressAttemptLog.record(kind: .byteStream, host: endpoint.host, bytes: data.count)
        let socket = fd
        try await dropOnFailure(generation, socket) {
            try data.withUnsafeBytes { raw in
                var sent = 0
                let total = raw.count
                let base = raw.bindMemory(to: UInt8.self).baseAddress!
                while sent < total {
                    try Self.wait(fd: socket, events: Int16(POLLOUT))
                    let n = DarwinOrGlibc.send(socket, base + sent, total - sent, 0)
                    if n <= 0 { throw StreamError.transport("send") }
                    sent += n
                }
            }
        }
    }

    public func receive(max: Int) async throws -> Data {
        try await open()
        let socket = fd
        return try await dropOnFailure(generation, socket) {
            try Self.wait(fd: socket, events: Int16(POLLIN))
            var buffer = [UInt8](repeating: 0, count: max)
            let n = buffer.withUnsafeMutableBytes { raw in
                DarwinOrGlibc.recv(socket, raw.baseAddress, raw.count, 0)
            }
            if n == 0 { throw StreamError.closedByPeer }
            if n < 0 {
                throw StreamError.transport("recv: \(String(cString: strerror(errno)))")
            }
            return Data(buffer.prefix(Int(n)))
        }
    }

    public func close() async {
        closes += 1
        // Callers waiting on an open end now, not when its address lookup returns.
        resumeOpenWaiters(with: .failure(StreamError.closedByPeer))
        release()
    }

    /// Lets go of the current connection. Unlike `close()`, a dial in flight survives it.
    private func release() {
        guard fd >= 0 else { return }
        if inFlight[fd, default: 0] > 0 {
            DarwinOrGlibc.shutdownSocket(fd)
            retiring.insert(fd)
        } else {
            DarwinOrGlibc.closeSocket(fd)
        }
        fd = -1
    }

    /// Runs `work` on the connection of `generation` and closes it if it fails: a failed
    /// send, a timeout or a peer that hung up leaves a connection nothing can use again,
    /// so the next call opens a fresh one instead of failing on the dead one (#257). A
    /// connection that a concurrent call already replaced is left alone.
    private func dropOnFailure<T: Sendable>(
        _ generation: Int,
        _ socket: Int32,
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        inFlight[socket, default: 0] += 1
        let result: Result<T, Error>
        do {
            result = .success(try await Self.offPool(work))
        } catch {
            result = .failure(error)
        }
        finished(socket)
        if case .failure = result, generation == self.generation { release() }
        return try result.get()
    }

    private func finished(_ socket: Int32) {
        let remaining = inFlight[socket, default: 1] - 1
        if remaining > 0 {
            inFlight[socket] = remaining
            return
        }
        inFlight[socket] = nil
        if retiring.remove(socket) != nil { DarwinOrGlibc.closeSocket(socket) }
    }

    private static func offPool<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func wait(fd: Int32, events: Int16, milliseconds: Int32 = 10_000) throws {
        var fds = [pollfd(fd: fd, events: events, revents: 0)]
        let ready = poll(&fds, nfds_t(1), milliseconds)
        if ready == 0 { throw StreamError.transport("io timeout") }
        if ready < 0 { throw StreamError.transport("poll") }
    }

    private static func connect(host: String, port: UInt16, numericHost: Bool) throws -> Int32 {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        #if os(Linux)
        hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        #else
        hints.ai_socktype = SOCK_STREAM
        #endif
        if numericHost {
            hints.ai_flags = AI_NUMERICHOST
        }
        var info: UnsafeMutablePointer<addrinfo>?
        let portString = String(port)
        let err = host.withCString { hostC in
            portString.withCString { portC in
                getaddrinfo(hostC, portC, &hints, &info)
            }
        }
        guard err == 0, let info else { throw StreamError.transport("getaddrinfo") }
        defer { freeaddrinfo(info) }
        var cursor: UnsafeMutablePointer<addrinfo>? = info
        var lastError = StreamError.transport("connect")
        while let current = cursor {
            let socketFD = socket(current.pointee.ai_family, current.pointee.ai_socktype, current.pointee.ai_protocol)
            if socketFD >= 0 {
                let connected = DarwinOrGlibc.connect(socketFD, current.pointee.ai_addr, current.pointee.ai_addrlen)
                if connected == 0 {
                    Self.applyIOTimeout(socketFD)
                    Self.suppressSIGPIPE(socketFD)
                    return socketFD
                }
                DarwinOrGlibc.closeSocket(socketFD)
                lastError = StreamError.transport("connect")
            }
            cursor = current.pointee.ai_next
        }
        throw lastError
    }

    /// A write to a socket the peer has closed raises SIGPIPE, which kills the app (#211:
    /// a broker that dropped the connection mid-export). With this the write fails with
    /// EPIPE and the delivery is retried. Linux gets the same from MSG_NOSIGNAL on send.
    private static func suppressSIGPIPE(_ socketFD: Int32) {
        #if canImport(Darwin)
        var on: Int32 = 1
        _ = setsockopt(socketFD, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #else
        // Linux has no socket option for this: `DarwinOrGlibc.send` passes MSG_NOSIGNAL.
        #endif
    }

    private static func applyIOTimeout(_ socketFD: Int32) {
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        _ = setsockopt(
            socketFD,
            SOL_SOCKET,
            SO_RCVTIMEO,
            &timeout,
            socklen_t(MemoryLayout<timeval>.size)
        )
        _ = setsockopt(
            socketFD,
            SOL_SOCKET,
            SO_SNDTIMEO,
            &timeout,
            socklen_t(MemoryLayout<timeval>.size)
        )
    }
}

private enum DarwinOrGlibc {
    static func send(_ fd: Int32, _ buf: UnsafeRawPointer?, _ len: Int, _ flags: Int32) -> Int {
        #if canImport(Darwin)
        return Darwin.send(fd, buf, len, flags)
        #else
        return Glibc.send(fd, buf, len, flags | Int32(MSG_NOSIGNAL))
        #endif
    }

    static func recv(_ fd: Int32, _ buf: UnsafeMutableRawPointer?, _ len: Int, _ flags: Int32) -> Int {
        #if canImport(Darwin)
        return Darwin.recv(fd, buf, len, flags)
        #else
        return Glibc.recv(fd, buf, len, flags)
        #endif
    }

    static func connect(
        _ fd: Int32,
        _ addr: UnsafePointer<sockaddr>?,
        _ len: socklen_t
    ) -> Int32 {
        #if canImport(Darwin)
        return Darwin.connect(fd, addr, len)
        #else
        return Glibc.connect(fd, addr, len)
        #endif
    }

    /// Ends both directions without freeing the descriptor, which wakes any call blocked on it.
    static func shutdownSocket(_ fd: Int32) {
        #if canImport(Darwin)
        _ = Darwin.shutdown(fd, SHUT_RDWR)
        #else
        _ = Glibc.shutdown(fd, Int32(SHUT_RDWR))
        #endif
    }

    static func closeSocket(_ fd: Int32) {
        #if canImport(Darwin)
        _ = Darwin.close(fd)
        #else
        _ = Glibc.close(fd)
        #endif
    }
}
