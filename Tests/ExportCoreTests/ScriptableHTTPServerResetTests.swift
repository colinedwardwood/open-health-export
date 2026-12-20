// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import Foundation
import NetEgress
import Testing
import TestSupport

/// #271: a client that resets before the response is written used to kill the whole
/// test process with SIGPIPE. Each reset client here is dropped and the server keeps
/// answering.
@Test func scriptableHTTPServerSurvivesClientsThatResetMidResponse() async throws {
    let server = ScriptableHTTPServer()
    try server.start()
    defer { server.stop() }
    let resets = 5
    for _ in 0..<resets {
        server.enqueue(
            ScriptableHTTPServer.Script(status: 200, body: Data(repeating: 0x41, count: 4 << 20))
        )
    }
    for _ in 0..<resets {
        // Closing with most of the 4 MiB response unread resets the connection while
        // the server is still writing it.
        let stream = POSIXByteStream(
            endpoint: try StreamEndpoint.parse(
                server.origin.absoluteString,
                allowedHosts: ["127.0.0.1"],
                allowInsecure: true
            )
        )
        try await stream.open()
        try await stream.send(Data("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".utf8))
        _ = try await stream.receive(max: 1)
        await stream.close()
    }

    let (_, response) = try await URLSession.shared.data(from: server.origin)
    #expect((response as? HTTPURLResponse)?.statusCode == 204)
    #expect(server.requests().count == resets + 1)
}
