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

@Test(.timeLimit(.minutes(2))) func deadlineReturnsWhileTheWorkIgnoresCancellation() async throws {
    let clock = ContinuousClock()
    let start = clock.now
    let cancelledAt = Stamp()
    // A control timer set for the same 100 ms on its own queue. On a loaded runner
    // both fire late together (11.8 s and 21.9 s have been seen, #289), so the checks
    // below measure the deadline against the control, not against the wall clock.
    let controlFiredAt = Stamp()
    DispatchQueue(label: "DeadlineTests.control").asyncAfter(deadline: .now() + .milliseconds(100)) {
        controlFiredAt.set(clock.now)
    }
    // Long enough that even a badly loaded runner fires both timers before it ends.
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
    let fired = try #require(cancelledAt.value, "the deadline never cancelled the work")
    while controlFiredAt.value == nil { try await Task.sleep(for: .milliseconds(10)) }
    let late = try #require(controlFiredAt.value) - start
    // The contract: the deadline fires on its own timer, not when the work ends 300 s in.
    // The cancel handler can run seconds after that timer on a loaded runner even when
    // the control is on time (3.1 s against 0.1 s, #330), so the slack is wide, and
    // still far short of the work's end.
    #expect(fired - start < late + .seconds(30), "the deadline fired \(fired - start) in; a plain timer took \(late)")
    // Getting the waiting task scheduled again is up to the pool as well (one loaded
    // runner took 6.8 s with its timers on time).
    #expect(returned < late + .seconds(15), "the wait returned \(returned) in; a plain timer took \(late)")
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
