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

    /// The next client, or nil when `accept` fails or the client is already gone. On a
    /// nonblocking listener, nil also when no client is waiting (EAGAIN).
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
        // Darwin hands out a client that inherits a nonblocking listener's O_NONBLOCK;
        // handlers read and write it blocking.
        let flags = fcntl(client, F_GETFL)
        if flags >= 0, flags & O_NONBLOCK != 0 { _ = fcntl(client, F_SETFL, flags & ~O_NONBLOCK) }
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

/// One accept thread over one listening socket, for test servers (#118). A server makes
/// a new acceptor for each `start`.
///
/// - The thread closes the listening socket itself, as the last thing it does, so no
///   later `start` and no other test can be handed that descriptor number while the
///   thread might still accept on it.
/// - The acceptor owns each connection: `handle` reads and writes it, and the acceptor
///   closes it afterwards. That lets `stop` shut down a connection mid-handle, so a
///   handler blocked on the peer returns at once.
/// - The thread holds only `AcceptState`, not the acceptor, so dropping the acceptor
///   stops it.
public final class LoopbackAcceptor: Sendable {
    private let state = AcceptState()

    /// Starts accepting on `fd` at once and owns it from then on. `handle` gets each
    /// connection on the accept thread, one at a time, and must not close it.
    public init(fd: Int32, name: String, handle: @escaping @Sendable (Int32) -> Void) {
        // Nonblocking, so a connection that goes away between `poll` and `accept` makes
        // `accept` fail with EAGAIN or ECONNABORTED instead of blocking past `stop`.
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
        let state = state
        let thread = Thread {
            state.acceptLoop(fd, handle)
            _ = close(fd)
            state.finish()
        }
        thread.name = name
        state.adopt(thread)
        thread.start()
    }

    /// Whether the accept thread has not yet ended.
    public var isRunning: Bool { state.isRunning }

    /// Ends the accept thread: it interrupts the connection being handled, then
    /// returns once the thread has ended and closed the socket. A handler is only
    /// waited out while it isn't blocked on its connection, such as a scripted delay.
    /// Called on the accept thread itself (a server freed by its own handler), it
    /// only marks the acceptor stopped: the thread ends when that handler returns.
    /// Any number of calls, from any threads at once, each return only after that.
    public func stop() {
        state.stop()
    }

    deinit { stop() }
}

/// `@unchecked Sendable`: every stored var is read and written under `lock`, by the
/// accept thread and by whichever thread calls `stop`.
private final class AcceptState: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private var running = true
    private var client: Int32 = -1
    private weak var thread: Thread?
    private let ended = DispatchSemaphore(value: 0)

    var isRunning: Bool { lock.withLock { running } }
    private var isStopped: Bool { lock.withLock { stopped } }

    func adopt(_ thread: Thread) { lock.withLock { self.thread = thread } }

    func finish() {
        lock.withLock { running = false }
        ended.signal()
    }

    func stop() {
        let onAcceptThread = lock.withLock {
            // Still open: the accept thread closes it only after clearing `client`,
            // under this lock.
            if !stopped, client >= 0 { _ = shutdown(client, Int32(SHUT_RDWR)) }
            stopped = true
            return Thread.current == thread
        }
        guard !onAcceptThread else { return }
        // Every caller waits, not only the first, and passes the signal on, so each
        // `stop` returns only once the thread has ended. The thread wakes from `poll`
        // at least every 100 ms to see `stopped`, and `accept` never blocks: the
        // listener is nonblocking.
        ended.wait()
        ended.signal()
    }

    func acceptLoop(_ fd: Int32, _ handle: (Int32) -> Void) {
        while !isStopped {
            var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&ready, 1, 100) > 0, !isStopped else { continue }
            guard let accepted = LoopbackListener.accept(fd) else { continue }
            let admitted = lock.withLock {
                if !stopped { client = accepted }
                return !stopped
            }
            if admitted { handle(accepted) }
            lock.withLock { client = -1 }
            _ = close(accepted)
        }
    }
}
