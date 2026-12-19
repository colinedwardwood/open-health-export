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
    let work = uncancellableWait(seconds: 5)
    let elapsed = await clock.measure {
        await Deadline.wait(for: work, atMost: .milliseconds(100))
    }
    // Well short of the 5 s the work takes, with room for a loaded CI runner.
    #expect(elapsed < .seconds(4))
    #expect(work.isCancelled)
}

@Test func deadlineReturnsAsSoonAsTheWorkFinishes() async {
    let clock = ContinuousClock()
    let work = Task<Void, Never> {}
    let elapsed = await clock.measure {
        await Deadline.wait(for: work, atMost: .seconds(30))
    }
    // Well short of the 30 s deadline, with room for a loaded CI runner.
    #expect(elapsed < .seconds(10))
    #expect(!work.isCancelled)
}
