// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import Foundation

/// HK-11: an observer completion receipt is consumed at most once on every callback path.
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
        let timer = Task { [self] in
            guard (try? await Task.sleep(for: budget)) != nil else { return }
            if finish() { onOverrun() }
        }
        await work()
        timer.cancel()
        finish()
    }

    deinit {
        finish()
    }
}
