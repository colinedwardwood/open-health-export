// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import AppServices
import Foundation
import Testing

/// A blocking socket wait ignores cancellation; this stands in for one.
private func uncancellableWait(seconds: Double) -> Task<Void, Never> {
    Task.detached {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            usleep(10_000)
        }
    }
}

@Test func deadlineReturnsWhileTheWorkIgnoresCancellation() async {
    let clock = ContinuousClock()
    let work = uncancellableWait(seconds: 5)
    let elapsed = await clock.measure {
        await Deadline.wait(for: work, atMost: .milliseconds(100))
    }
    #expect(elapsed < .seconds(2))
    #expect(work.isCancelled)
}

@Test func deadlineReturnsAsSoonAsTheWorkFinishes() async {
    let clock = ContinuousClock()
    let work = Task<Void, Never> {}
    let elapsed = await clock.measure {
        await Deadline.wait(for: work, atMost: .seconds(30))
    }
    #expect(elapsed < .seconds(2))
    #expect(!work.isCancelled)
}
