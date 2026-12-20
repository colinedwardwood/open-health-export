// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

/// One delivery at a time on a pipe. Runs of different metrics can overlap on one
/// destination, and a delivery can close the connection when it ends or fails, so without
/// this one delivery could close a connection another is still using, or two exchanges
/// could interleave their frames. Shared by the MQTT and companion sinks.
public actor PipeGate {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    func acquire() async {
        guard busy else {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    /// Hands the pipe straight to the next waiter, in arrival order.
    func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }

    public func run<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        await acquire()
        defer { release() }
        // A delivery cancelled while it waited its turn must not publish when it gets it.
        try Task.checkCancellation()
        return try await body()
    }
}
