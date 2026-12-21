// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import AppServices
import CoreDomain
import Testing

/// #254: a 30-day Health grant on iOS 27 is said on Status, with how far reads go
/// and where to share more; full history says nothing.
@Test func fullHealthHistoryShowsNoNotice() {
    #expect(StatusNotices.limitedHistoryNotice([:]) == nil)
}

@Test func oneLimitedTypeIsNamedWithItsFirstReadableDay() throws {
    let notice = try #require(StatusNotices.limitedHistoryNotice([MetricID(rawValue: "heartRate"): "2026-11-21"]))
    #expect(notice.id == "limited-health-history")
    #expect(notice.tone == .attention)
    #expect(notice.title.english == "Health shares only recent history")
    #expect(notice.detail.english == "Apple Health lets \(ProductName.display) read Heart rate only from 2026-11-21 onward, so nothing earlier is exported. To share all of it, open the Health app, tap your profile, then Apps, then \(ProductName.display).")
}

@Test func severalLimitedTypesStartingTheSameDayShareThatDay() throws {
    let notice = try #require(StatusNotices.limitedHistoryNotice([
        MetricID(rawValue: "heartRate"): "2026-11-21",
        MetricID(rawValue: "stepCount"): "2026-11-21",
    ]))
    #expect(notice.detail.english.contains("read 2 types only from 2026-11-21 onward"))
}

@Test func severalLimitedTypesStartingOnDifferentDaysGiveTheSpan() throws {
    let notice = try #require(StatusNotices.limitedHistoryNotice([
        MetricID(rawValue: "heartRate"): "2026-11-20",
        MetricID(rawValue: "stepCount"): "2026-11-23",
        MetricID(rawValue: "bodyMass"): "2026-11-21",
    ]))
    #expect(notice.detail.english.contains("read 3 types only from between 2026-11-20 and 2026-11-23 onward"))
}
