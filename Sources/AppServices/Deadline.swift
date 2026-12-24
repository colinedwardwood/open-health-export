// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import Foundation

/// Waits for best-effort work for at most a deadline.
public enum Deadline {
    /// Returns when `task` finishes or `deadline` passes, whichever is first; at the
    /// deadline the task is cancelled and left running. A task group would instead wait
    /// for it, and work blocked in a socket connect or read does not observe cancellation.
    public static func wait(for task: Task<Void, Never>, atMost deadline: Duration) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resume = ResumeOnce(continuation)
            Task {
                await task.value
                resume()
            }
            // A Dispatch timer on a serial queue of its own, not a Task or a global queue:
            // neither gets a thread while the late work keeps every pool thread blocked.
            let (seconds, attoseconds) = deadline.components
            timerQueue.asyncAfter(
                deadline: .now() + Double(seconds) + Double(attoseconds) / 1e18
            ) {
                task.cancel()
                resume()
            }
        }
    }
}

private let timerQueue = DispatchQueue(label: "Deadline.timer")

/// Resumes a continuation the first time it is called, from whichever task gets there first.
///
/// Unchecked Sendable: `continuation` is only touched under `lock`.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?

    init(_ continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
    }

    func callAsFunction() {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume()
    }
}
