// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import TestSupport
import NetEgress
import Testing

/// Prior-knowledge HTTP/2 over plaintext TCP so Linux CI can exercise the QA-10
/// framer without an in-repo TLS stack. Darwin still covers TLS+ALPN `h2`.
final class LocalHTTP2CleartextServer: @unchecked Sendable {
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    /// Bumped by every `start` and `stop`, so an accept thread from an earlier `start`
    /// sees it is stale and ends, even once a restart is listening again.
    private var generation = 0
    private var acceptThread: Thread?
    private var sawPreface = false
    private var requests = 0
    private(set) var port: UInt16 = 0

    var prefaceSeen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return sawPreface
    }

    var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    func start() throws {
        guard let (fd, bound) = LoopbackListener.open(backlog: 8) else { throw StreamError.badPort }
        port = bound
        lock.lock()
        listenFD = fd
        generation += 1
        let current = generation
        lock.unlock()
        let thread = Thread { [weak self] in
            self?.acceptLoop(fd, generation: current)
        }
        acceptThread = thread
        thread.start()
    }

    func stop() {
        lock.lock()
        let fd = listenFD
        listenFD = -1
        generation += 1
        lock.unlock()
        if fd >= 0 {
            #if canImport(Darwin)
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            _ = Darwin.close(fd)
            #else
            _ = Glibc.shutdown(fd, Int32(SHUT_RDWR))
            _ = Glibc.close(fd)
            #endif
        }
        acceptThread = nil
        port = 0
    }

    deinit { stop() }

    /// Whether the `start` that made `generation` is still the live one. The accept
    /// thread reads it while `start` and `stop` write it from the test's thread, so
    /// both go through `lock`.
    private func isCurrent(_ generation: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return self.generation == generation
    }

    /// `fd` is the socket `start` opened, passed in so this thread never reads
    /// `listenFD` itself.
    private func acceptLoop(_ fd: Int32, generation: Int) {
        while isCurrent(generation) {
            var addr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &addr) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(fd, $0, &len)
                }
            }
            if client < 0 {
                if !isCurrent(generation) { return }
                continue
            }
            handle(client: client)
        }
    }

    private func handle(client fd: Int32) {
        defer {
            #if canImport(Darwin)
            _ = Darwin.close(fd)
            #else
            _ = Glibc.close(fd)
            #endif
        }
        var inbound = Data()
        var prefaceOK = false
        while true {
            var buffer = [UInt8](repeating: 0, count: 4_096)
            let n = buffer.withUnsafeMutableBytes { raw in
                #if canImport(Darwin)
                Darwin.recv(fd, raw.baseAddress, raw.count, 0)
                #else
                Glibc.recv(fd, raw.baseAddress, raw.count, 0)
                #endif
            }
            if n <= 0 { return }
            inbound.append(contentsOf: buffer.prefix(Int(n)))
            if !prefaceOK {
                guard inbound.count >= HTTP2Frame.clientPreface.count else { continue }
                guard inbound.prefix(HTTP2Frame.clientPreface.count) == HTTP2Frame.clientPreface else { return }
                inbound.removeSubrange(0 ..< HTTP2Frame.clientPreface.count)
                prefaceOK = true
                lock.lock()
                sawPreface = true
                lock.unlock()
                _ = sendAll(fd, HTTP2Frame.settings([]))
            }
            while let frame = HTTP2Frame.pop(from: &inbound) {
                switch frame.type {
                case 0x4 where frame.flags & 0x1 == 0:
                    _ = sendAll(fd, HTTP2Frame.settingsAck())
                case 0x6:
                    _ = sendAll(fd, HTTP2Frame.pingAck(frame.payload))
                case 0x1, 0x0:
                    if frame.flags & 0x1 == 0x1 {
                        lock.lock()
                        requests += 1
                        lock.unlock()
                        _ = sendAll(fd, HTTP2Frame.status204(streamID: frame.streamID))
                        return
                    }
                default:
                    break
                }
            }
        }
    }

    private func sendAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var sent = 0
            let total = raw.count
            let base = raw.bindMemory(to: UInt8.self).baseAddress!
            while sent < total {
                let n: Int
                #if canImport(Darwin)
                n = Darwin.send(fd, base + sent, total - sent, 0)
                #else
                n = Glibc.send(fd, base + sent, total - sent, 0)
                #endif
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }
}

enum HTTP2CleartextClient {
    static func post(port: UInt16, path: String, body: Data) async throws {
        let stream = POSIXByteStream(
            endpoint: try StreamEndpoint.parse(
                "http://127.0.0.1:\(port)",
                allowedHosts: ["127.0.0.1"],
                allowInsecure: true
            )
        )
        try await stream.open()
        try await stream.send(HTTP2Frame.clientPreface + HTTP2Frame.settings([]))
        var inbound = Data()
        var settingsAcked = false
        var saw204 = false
        var posted = false
        do {
            for _ in 0 ..< 32 {
                inbound.append(try await stream.receive(max: 4_096))
                while let frame = HTTP2Frame.pop(from: &inbound) {
                    if frame.type == 0x4, frame.flags & 0x1 == 0 {
                        try await stream.send(HTTP2Frame.settingsAck())
                        settingsAcked = true
                    }
                    if frame.type == 0x1, frame.payload == Data([0x89]) {
                        saw204 = true
                    }
                }
                if settingsAcked, !posted {
                    try await stream.send(
                        HTTP2Frame.postHeaders(streamID: 1, path: path)
                            + HTTP2Frame.data(streamID: 1, body: body, endStream: true)
                    )
                    posted = true
                }
                if saw204 {
                    await stream.close()
                    return
                }
            }
        } catch {
            await stream.close()
            throw error
        }
        await stream.close()
        throw StreamError.transport("http2-cleartext")
    }
}

@Test func posixLoopbackSpeaksPriorKnowledgeHTTP2() async throws {
    let server = LocalHTTP2CleartextServer()
    try server.start()
    defer { server.stop() }
    try await HTTP2CleartextClient.post(port: server.port, path: "/hook", body: Data("gzip-body".utf8))
    #expect(server.prefaceSeen)
    #expect(server.requestCount == 1)
}
