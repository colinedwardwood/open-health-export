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
