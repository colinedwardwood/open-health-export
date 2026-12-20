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
        // the server is still writing it: a socket closed with unread received data
        // sends RST, not FIN (RFC 2525 §2.17, on both Darwin and Linux). Without the
        // fix this test dies of SIGPIPE (signal 13) on the server's next write.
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

    // A raw request rather than URLSession, which Linux keeps in FoundationNetworking.
    let after = POSIXByteStream(
        endpoint: try StreamEndpoint.parse(
            server.origin.absoluteString,
            allowedHosts: ["127.0.0.1"],
            allowInsecure: true
        )
    )
    try await after.open()
    try await after.send(Data("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n".utf8))
    var head = Data()
    while head.count < 12 {
        let chunk = try await after.receive(max: 12 - head.count)
        if chunk.isEmpty { break }
        head.append(chunk)
    }
    let status = String(decoding: head, as: UTF8.self)
    await after.close()
    #expect(status == "HTTP/1.1 204", "\(status)")
    #expect(server.requests().count == resets + 1)
}
