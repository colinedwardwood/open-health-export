// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import AppServices
import Foundation
import Testing

/// A blocking socket wait ignores cancellation; this stands in for one. It blocks its
/// own thread, not one of the concurrency pool's, so a busy test run isn't starved.
private func uncancellableWait(seconds: Double) -> Task<Void, Never> {
    Task.detached {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            Thread.detachNewThread {
                Thread.sleep(forTimeInterval: seconds)
                done.resume()
            }
        }
    }
}

@Test func deadlineReturnsWhileTheWorkIgnoresCancellation() async throws {
    let clock = ContinuousClock()
    let start = clock.now
    let cancelledAt = Stamp()
    let wait = uncancellableWait(seconds: 300)
    // The deadline's timer cancels the work, and the handler runs right there on the
    // timer's queue, so this stamp is when the deadline fired, whatever the pool is doing.
    let work = Task.detached {
        await withTaskCancellationHandler {
            await wait.value
        } onCancel: {
            cancelledAt.set(clock.now)
        }
    }
    await Deadline.wait(for: work, atMost: .milliseconds(100))
    let returned = clock.now - start
    // The contract: the deadline fires on time, not when the work ends. On loaded iOS
    // simulator runners this timer has fired 11.8 s and 21.9 s after a 100 ms deadline
    // (#289), so the work takes 300 s and the bound is 60 s: a fifth of the work, and
    // nearly three times the slowest firing seen.
    let fired = try #require(cancelledAt.value, "the deadline never cancelled the work")
    #expect(fired - start < .seconds(60))
    // Getting the waiting task scheduled again is up to the runner (one loaded runner
    // took 6.8 s); it only has to be well short of the 300 s the work takes.
    #expect(returned < .seconds(120))
}

private final class Stamp: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ContinuousClock.Instant?
    func set(_ instant: ContinuousClock.Instant) { lock.withLock { stored = instant } }
    var value: ContinuousClock.Instant? { lock.withLock { stored } }
}

@Test func deadlineReturnsAsSoonAsTheWorkFinishes() async {
    let clock = ContinuousClock()
    let work = Task<Void, Never> {}
    let elapsed = await clock.measure {
        await Deadline.wait(for: work, atMost: .seconds(60))
    }
    // The deadline cancels the work when it fires, so an uncancelled task shows the wait
    // returned because the work finished. Elapsed time alone isn't the check: on a
    // loaded iOS simulator runner, scheduling the finished task's resume once took 13 s.
    #expect(!work.isCancelled)
    #expect(elapsed < .seconds(60))
}
