// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing
import TestSupport

/// #118: `stop` returns only after the accept thread has ended, and closes the socket
/// only then, so its descriptor number can't be handed to anything else while the
/// thread could still accept on it.
@Test func stoppingAnAcceptorEndsItsThreadBeforeClosingTheSocket() throws {
    let (fd, _) = try #require(LoopbackListener.open())
    let acceptor = LoopbackAcceptor(fd: fd, name: "ohe.test-acceptor") { close($0) }
    #expect(acceptor.isRunning)
    #expect(fcntl(fd, F_GETFD) != -1, "the socket closed while the thread was accepting")
    acceptor.stop()
    // Once `stop` returns, the descriptor number is free for reuse by tests running
    // alongside this one, so the thread having ended is what is checked here.
    #expect(!acceptor.isRunning)
    acceptor.stop()
}

/// A server stopped and started again answers on its new socket, with no earlier
/// accept thread left behind.
@Test func aRestartedServerAcceptsOnlyThroughItsLatestStart() async throws {
    let server = ScriptableHTTPServer()
    server.setFallback(ScriptableHTTPServer.Script(status: 204))
    for _ in 0..<3 {
        try server.start()
        #expect(server.isAccepting)
        server.stop()
        #expect(!server.isAccepting)
    }
    try server.start()
    let (_, response) = try await URLSession.shared.data(from: server.origin.appendingPathComponent("ping"))
    #expect((response as? HTTPURLResponse)?.statusCode == 204)
    server.stop()
    #expect(!server.isAccepting)
}

/// `stop` waits out a connection the thread is still handling, however long it takes,
/// rather than returning with the thread alive.
@Test func stoppingAnAcceptorWaitsForTheConnectionItIsHandling() throws {
    let (fd, port) = try #require(LoopbackListener.open())
    let handling = DispatchSemaphore(value: 0)
    let acceptor = LoopbackAcceptor(fd: fd, name: "ohe.test-acceptor") { client in
        handling.signal()
        Thread.sleep(forTimeInterval: 0.5)
        close(client)
    }
    #if os(Linux)
    let peer = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
    #else
    let peer = socket(AF_INET, SOCK_STREAM, 0)
    #endif
    defer { close(peer) }
    var addr = sockaddr_in()
    #if !os(Linux)
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    #endif
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr = in_addr(s_addr: in_addr_t(UInt32(0x7F00_0001).bigEndian))
    let connected = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(peer, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    #expect(connected == 0)
    #expect(handling.wait(timeout: .now() + 10) == .success)
    let started = ContinuousClock.now
    acceptor.stop()
    #expect(!acceptor.isRunning)
    #expect(ContinuousClock.now - started >= .milliseconds(300), "stop returned before the handler finished")
}
