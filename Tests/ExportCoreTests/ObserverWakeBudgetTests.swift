// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import Foundation
import RunJournal
import Testing

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

/// #208: an export that blocks still has its observer delivery acknowledged once the
/// budget passes, and the overrun is reported once.
@Test func aBlockedWakeIsAcknowledgedWithinItsBudget() async throws {
    let acknowledged = Counter()
    let overruns = Counter()
    let receipt = ObserverCompletionReceipt { acknowledged.increment() }
    let release = AsyncStream<Void>.makeStream()
    receipt.finish(
        startingWork: { for await _ in release.stream {} },
        within: .milliseconds(50),
        onOverrun: { overruns.increment() }
    )
    // The loop ends as soon as the work is done; the long limit is for loaded CI runners.
    let deadline = ContinuousClock.now + .seconds(60)
    while acknowledged.count == 0, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(acknowledged.count == 1)
    #expect(overruns.count == 1)
    release.continuation.finish()
    try await Task.sleep(for: .milliseconds(100))
    // The export ending later doesn't acknowledge twice.
    #expect(acknowledged.count == 1)
    #expect(overruns.count == 1)
}

@Test func aWakeThatFinishesInTimeIsAcknowledgedOnceWithNoOverrun() async throws {
    let acknowledged = Counter()
    let overruns = Counter()
    let receipt = ObserverCompletionReceipt { acknowledged.increment() }
    await receipt.finish(after: {}, within: .milliseconds(50), onOverrun: { overruns.increment() })
    try await Task.sleep(for: .milliseconds(150))
    #expect(acknowledged.count == 1)
    #expect(overruns.count == 0)
}

/// #208: overruns for several types land at once; every one is kept.
@Test func concurrentWakeLedgerAppendsKeepEveryRecord() async throws {
    let path = FileManager.default.temporaryDirectory
        .appendingPathComponent("ohe-overruns-\(UUID().uuidString).log").path
    defer { try? FileManager.default.removeItem(atPath: path) }
    let ledger = WakeLedger(path: path)
    await withTaskGroup(of: Void.self) { group in
        for index in 0 ..< 64 {
            group.addTask {
                try? ledger.append(WakeRecord(trigger: .observerQuery, atEpoch: TimeInterval(index)))
            }
        }
    }
    #expect(Set(try ledger.records().map(\.atEpoch)) == Set((0 ..< 64).map(TimeInterval.init)))
}

/// #208: the budget is armed on the callback thread, so a wake is acknowledged on time
/// even while every cooperative-pool thread is blocked and the export can't start.
@Test func aWakeIsAcknowledgedWhileTheTaskPoolIsSaturated() {
    let acknowledged = Counter()
    let gate = DispatchSemaphore(value: 0)
    let blockers = ProcessInfo.processInfo.activeProcessorCount * 2
    let blocking = (0 ..< blockers).map { _ in Task.detached { blockThread(on: gate) } }
    defer {
        for _ in 0 ..< blockers { gate.signal() }
        blocking.forEach { $0.cancel() }
    }
    let callback = Thread {
        let receipt = ObserverCompletionReceipt { acknowledged.increment() }
        receipt.finish(startingWork: {}, within: .milliseconds(50), onOverrun: {})
    }
    callback.start()
    // Polled on this thread: the test can't count on the pool either. The loop ends as
    // soon as the acknowledgement lands; the long limit is for loaded CI runners.
    let deadline = Date().addingTimeInterval(60)
    while acknowledged.count == 0, Date() < deadline {
        usleep(10_000)
    }
    #expect(acknowledged.count == 1)
}

/// Holds a cooperative-pool thread until `gate` is signalled.
private func blockThread(on gate: DispatchSemaphore) {
    gate.wait()
}
