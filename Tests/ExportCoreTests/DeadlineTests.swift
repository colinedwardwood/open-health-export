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

@Test func deadlineReturnsWhileTheWorkIgnoresCancellation() async {
    let clock = ContinuousClock()
    let work = uncancellableWait(seconds: 60)
    let elapsed = await clock.measure {
        await Deadline.wait(for: work, atMost: .milliseconds(100))
    }
    // Half the 60 s the work takes: a wait that waited for the work can't pass, and a
    // loaded CI runner has room (one took 6.8 s to return from a 100 ms deadline).
    #expect(elapsed < .seconds(30))
    #expect(work.isCancelled)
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
