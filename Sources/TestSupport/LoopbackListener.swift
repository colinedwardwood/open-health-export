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
/// a new acceptor for each `start`. The thread closes the socket itself, as the last
/// thing it does, so no later `start`, and no other test, can be handed the descriptor
/// number while this thread might still accept on it.
///
/// `@unchecked Sendable`: `stopped`, `running` and `thread` are read by the accept
/// thread and written by `init`, `stop` and the thread itself, always under `lock`.
public final class LoopbackAcceptor: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private var running = true
    private var thread: Thread?
    private let ended = DispatchSemaphore(value: 0)

    /// Starts accepting on `fd` at once and owns it from then on. `handle` gets each
    /// connection and must close it; it runs on the accept thread, one at a time.
    public init(fd: Int32, name: String, handle: @escaping @Sendable (Int32) -> Void) {
        let thread = Thread { [self] in
            acceptLoop(fd, handle)
            _ = close(fd)
            lock.withLock { running = false }
            ended.signal()
        }
        thread.name = name
        lock.withLock { self.thread = thread }
        thread.start()
    }

    /// Whether the accept thread has not yet ended.
    public var isRunning: Bool { lock.withLock { running } }

    /// Ends the accept thread and returns once it has ended and closed the socket,
    /// however long a connection it is handling takes. Called on the accept thread
    /// itself (a server freed by its own handler), it only marks the acceptor stopped:
    /// the thread ends when that handler returns. Calling it again does nothing.
    public func stop() {
        let (first, onAcceptThread) = lock.withLock {
            defer { stopped = true }
            return (!stopped, Thread.current == thread)
        }
        guard first, !onAcceptThread else { return }
        // The thread wakes from `poll` at least every 100 ms to see `stopped`.
        ended.wait()
    }

    deinit { stop() }

    private var isStopped: Bool { lock.withLock { stopped } }

    private func acceptLoop(_ fd: Int32, _ handle: (Int32) -> Void) {
        while !isStopped {
            var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&ready, 1, 100) > 0, !isStopped else { continue }
            let client = accept(fd, nil, nil)
            guard client >= 0 else { continue }
            handle(client)
        }
    }
}
