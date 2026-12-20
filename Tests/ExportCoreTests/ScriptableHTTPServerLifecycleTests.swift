// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import Foundation
import Testing
import TestSupport

/// Polls `condition` for up to five seconds.
private func eventually(_ condition: () -> Bool) async throws -> Bool {
    for _ in 0..<100 {
        if condition() { return true }
        try await Task.sleep(for: .milliseconds(50))
    }
    return condition()
}

/// #118: a server stopped and started again keeps one accept thread, not one per
/// `start`: each earlier thread sees it is stale and ends, even while a later
/// `start` is listening.
@Test func aRestartedServerLeavesNoEarlierAcceptThreadRunning() async throws {
    let server = ScriptableHTTPServer()
    server.setFallback(ScriptableHTTPServer.Script(status: 204))
    for _ in 0..<3 {
        try server.start()
        server.stop()
    }
    try server.start()
    #expect(try await eventually { server.acceptLoopsRunning == 1 }, "\(server.acceptLoopsRunning) accept threads")

    let (_, response) = try await URLSession.shared.data(from: server.origin.appendingPathComponent("ping"))
    #expect((response as? HTTPURLResponse)?.statusCode == 204)

    server.stop()
    #expect(try await eventually { server.acceptLoopsRunning == 0 }, "\(server.acceptLoopsRunning) accept threads")
}
