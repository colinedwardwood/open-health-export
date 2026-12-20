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
}

/// One accept thread over one listening socket, for test servers (#118). A server makes
/// a new acceptor for each `start`. `stop` returns only once the thread has ended, and
/// closes the socket only then, so no later `start`, and no other test, can be handed
/// the descriptor number while this thread might still accept on it.
///
/// `@unchecked Sendable`: `stopped` and `running` are read by the accept thread and
/// written by `stop` and the thread itself, always under `lock`.
public final class LoopbackAcceptor: @unchecked Sendable {
    private let fd: Int32
    private let lock = NSLock()
    private var stopped = false
    private var running = false
    private let ended = DispatchSemaphore(value: 0)

    /// Starts accepting on `fd` at once. `handle` gets each connection and must close
    /// it; it runs on the accept thread, one connection at a time.
    public init(fd: Int32, name: String, handle: @escaping @Sendable (Int32) -> Void) {
        self.fd = fd
        running = true
        let thread = Thread { [self] in
            acceptLoop(handle)
            lock.withLock { running = false }
            ended.signal()
        }
        thread.name = name
        thread.start()
    }

    /// Whether the accept thread has not yet ended.
    public var isRunning: Bool { lock.withLock { running } }

    /// Ends the accept thread, waiting for a connection it is handling, then closes
    /// the socket. Calling it again does nothing.
    public func stop() {
        let first = lock.withLock {
            defer { stopped = true }
            return !stopped
        }
        guard first else { return }
        // The thread wakes from `poll` at least every 100 ms to see `stopped`.
        _ = ended.wait(timeout: .now() + 30)
        _ = close(fd)
    }

    deinit { stop() }

    private var isStopped: Bool { lock.withLock { stopped } }

    private func acceptLoop(_ handle: (Int32) -> Void) {
        while !isStopped {
            var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&ready, 1, 100) > 0, !isStopped else { continue }
            let client = accept(fd, nil, nil)
            guard client >= 0 else { continue }
            handle(client)
        }
    }
}
