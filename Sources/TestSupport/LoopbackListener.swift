// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// A listening TCP socket on 127.0.0.1 at a port the system picks, for test servers.
public enum LoopbackListener {
    /// The listening descriptor and its port, or nil when any step fails (the
    /// descriptor is closed then).
    public static func open(backlog: Int32 = 16) -> (fd: Int32, port: UInt16)? {
        #if os(Linux)
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard fd >= 0 else { return nil }
        var reuse: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        #if !os(Linux)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: in_addr_t(UInt32(0x7F00_0001).bigEndian))
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ready = withUnsafeMutablePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, len) == 0 && listen(fd, backlog) == 0 && getsockname(fd, $0, &len) == 0
            }
        }
        guard ready else {
            _ = close(fd)
            return nil
        }
        return (fd, UInt16(bigEndian: UInt16(addr.sin_port)))
    }

    /// The next client, or nil when `accept` fails or the client is already gone.
    /// A client that resets mid-response must not kill the test process with SIGPIPE
    /// (#271), so Darwin sets `SO_NOSIGPIPE` here. That fails with EINVAL on a
    /// connection the client reset before `accept` returned, which is closed and
    /// skipped. Linux has no such option: `sendAll` passes `MSG_NOSIGNAL`.
    public static func accept(_ listenFD: Int32) -> Int32? {
        #if canImport(Darwin)
        let client = Darwin.accept(listenFD, nil, nil)
        #else
        let client = Glibc.accept(listenFD, nil, nil)
        #endif
        guard client >= 0 else { return nil }
        #if canImport(Darwin)
        var on: Int32 = 1
        guard setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            _ = close(client)
            return nil
        }
        #endif
        return client
    }

    /// Writes all of `data`, false once the peer is gone. Never raises SIGPIPE.
    public static func sendAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < raw.count {
                #if canImport(Darwin)
                let n = send(fd, base + sent, raw.count - sent, 0)
                #else
                let n = send(fd, base + sent, raw.count - sent, Int32(MSG_NOSIGNAL))
                #endif
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }
}
