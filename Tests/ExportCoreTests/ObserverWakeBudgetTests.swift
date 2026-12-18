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
    let wake = Task {
        await receipt.finish(
            after: { try? await Task.sleep(for: .seconds(30)) },
            within: .milliseconds(50),
            onOverrun: { overruns.increment() }
        )
    }
    let deadline = ContinuousClock.now + .seconds(5)
    while acknowledged.count == 0, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(acknowledged.count == 1)
    #expect(overruns.count == 1)
    wake.cancel()
    await wake.value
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
