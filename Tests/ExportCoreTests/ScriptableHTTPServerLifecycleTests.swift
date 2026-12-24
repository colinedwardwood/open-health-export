// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import TestSupport

/// A socket connected to 127.0.0.1:`port`, or nil.
private func connectedPeer(_ port: UInt16) -> Int32? {
    #if os(Linux)
    let peer = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
    #else
    let peer = socket(AF_INET, SOCK_STREAM, 0)
    #endif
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
    guard connected == 0 else {
        close(peer)
        return nil
    }
    return peer
}

/// #118: `stop` returns only after the accept thread has ended, and closes the socket
/// only then, so its descriptor number can't be handed to anything else while the
/// thread could still accept on it.
@Test func stoppingAnAcceptorEndsItsThreadBeforeClosingTheSocket() throws {
    let (fd, _) = try #require(LoopbackListener.open())
    let acceptor = LoopbackAcceptor(fd: fd, name: "ohe.test-acceptor") { _ in }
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
    }
    let peer = try #require(connectedPeer(port))
    defer { close(peer) }
    #expect(handling.wait(timeout: .now() + 10) == .success)
    let started = ContinuousClock.now
    acceptor.stop()
    #expect(!acceptor.isRunning)
    #expect(ContinuousClock.now - started >= .milliseconds(300), "stop returned before the handler finished")
}

/// A handler blocked reading a peer that never sends doesn't hold `stop` up: `stop`
/// shuts the connection down and the read returns.
@Test func stoppingAnAcceptorInterruptsAHandlerBlockedOnItsPeer() throws {
    let (fd, port) = try #require(LoopbackListener.open())
    let handling = DispatchSemaphore(value: 0)
    let acceptor = LoopbackAcceptor(fd: fd, name: "ohe.test-acceptor") { client in
        handling.signal()
        var byte: UInt8 = 0
        _ = recv(client, &byte, 1, 0)
    }
    let peer = try #require(connectedPeer(port))
    defer { close(peer) }
    #expect(handling.wait(timeout: .now() + 10) == .success)
    let started = ContinuousClock.now
    acceptor.stop()
    #expect(!acceptor.isRunning)
    #expect(ContinuousClock.now - started < .seconds(5), "stop waited on the blocked read")
}

/// An acceptor dropped without `stop` still ends its thread and closes its socket:
/// the thread doesn't keep the acceptor alive.
@Test func droppingAnAcceptorStopsIt() throws {
    let (fd, port) = try #require(LoopbackListener.open())
    var acceptor: LoopbackAcceptor? = LoopbackAcceptor(fd: fd, name: "ohe.test-acceptor") { _ in }
    weak let dropped = acceptor
    #expect(acceptor?.isRunning == true)
    acceptor = nil
    #expect(dropped == nil, "something still holds the acceptor")
    // Its `deinit` stopped it and waited for the thread, which closed the socket.
    #expect(connectedPeer(port) == nil, "the port still accepts connections")
}

/// Several `stop` calls at once each return only after the thread has ended, not
/// just the first.
@Test func concurrentStopsEachWaitForTheThreadToEnd() throws {
    let (fd, port) = try #require(LoopbackListener.open())
    let handling = DispatchSemaphore(value: 0)
    let acceptor = LoopbackAcceptor(fd: fd, name: "ohe.test-acceptor") { _ in
        handling.signal()
        Thread.sleep(forTimeInterval: 0.3)
    }
    let peer = try #require(connectedPeer(port))
    defer { close(peer) }
    #expect(handling.wait(timeout: .now() + 10) == .success)
    let earlyReturns = Counter()
    DispatchQueue.concurrentPerform(iterations: 4) { _ in
        acceptor.stop()
        if acceptor.isRunning { earlyReturns.increment() }
    }
    #expect(earlyReturns.value == 0, "a stop returned while the thread was still running")
}

/// Starts and stops racing on one server run one at a time: afterwards the server is
/// either stopped with port 0, or accepting on the port it reports.
@Test func concurrentStartsAndStopsLeaveAConsistentServer() async throws {
    let server = ScriptableHTTPServer()
    server.setFallback(ScriptableHTTPServer.Script(status: 204))
    DispatchQueue.concurrentPerform(iterations: 16) { index in
        if index.isMultiple(of: 2) { try? server.start() } else { server.stop() }
    }
    if server.isAccepting {
        #expect(server.port != 0)
        let (_, response) = try await URLSession.shared.data(from: server.origin.appendingPathComponent("ping"))
        #expect((response as? HTTPURLResponse)?.statusCode == 204)
    } else {
        #expect(server.port == 0)
    }
    server.stop()
    #expect(!server.isAccepting && server.port == 0)
}

/// `@unchecked Sendable`: `count` is only touched under `lock`.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}
