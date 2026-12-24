// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import Foundation

/// HK-11: an observer completion receipt is consumed at most once on every callback path.
///
/// Unchecked Sendable: `completion` is only touched under `lock`.
public final class ObserverCompletionReceipt: @unchecked Sendable {
    private let lock = NSLock()
    private var completion: (() -> Void)?

    public init(completion: @escaping () -> Void) {
        self.completion = completion
    }

    /// True when this call acknowledged the delivery, false when an earlier one had.
    @discardableResult
    public func finish() -> Bool {
        let callback: (() -> Void)?
        lock.lock()
        callback = completion
        completion = nil
        lock.unlock()
        callback?()
        return callback != nil
    }

    /// #208: HealthKit backs off background delivery for a wake it never sees
    /// acknowledged, and iOS can suspend the app partway through an export. So the
    /// delivery is acknowledged when `work` returns or once `budget` has passed,
    /// whichever is first. `onOverrun` runs only when the budget acknowledged it.
    public func finish(
        after work: () async -> Void,
        within budget: Duration,
        onOverrun: @escaping @Sendable () -> Void
    ) async {
        let timer = armBudget(budget, onOverrun: onOverrun)
        await work()
        timer.cancel()
        finish()
    }

    /// The same, for a caller on a callback thread: the budget is armed before this
    /// returns, so it runs even while the task pool is too busy to start `work`.
    public func finish(
        startingWork work: @escaping @Sendable () async -> Void,
        within budget: Duration,
        onOverrun: @escaping @Sendable () -> Void
    ) {
        let timer = armBudget(budget, onOverrun: onOverrun)
        Task { [self] in
            await work()
            timer.cancel()
            finish()
        }
    }

    /// A serial queue of its own: unlike the task pool and the global queues, it gets a
    /// thread even while every pool thread is blocked.
    private static let budgetQueue = DispatchQueue(label: "ObserverCompletionReceipt.budget")

    /// A Dispatch timer, not a Task: the acknowledgement must not wait for a free
    /// thread in a cooperative pool the export may be keeping busy.
    private func armBudget(_ budget: Duration, onOverrun: @escaping @Sendable () -> Void) -> DispatchWorkItem {
        let timer = DispatchWorkItem { [self] in
            if finish() { onOverrun() }
        }
        let (seconds, attoseconds) = budget.components
        Self.budgetQueue.asyncAfter(
            deadline: .now() + Double(seconds) + Double(attoseconds) / 1e18,
            execute: timer
        )
        return timer
    }

    deinit {
        finish()
    }
}
