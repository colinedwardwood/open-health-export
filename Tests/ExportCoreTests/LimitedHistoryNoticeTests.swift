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
    #expect(notice.detail.english == "Apple Health lets \(ProductName.display) read only recent history: Heart rate from 2026-11-21. Nothing earlier is exported. To share all of it, open the Health app, tap your profile, then Apps, then \(ProductName.display).")
}

@Test func eachLimitedTypeIsNamedWithItsOwnFirstDay() throws {
    let notice = try #require(StatusNotices.limitedHistoryNotice([
        MetricID(rawValue: "heartRate"): "2026-11-20",
        MetricID(rawValue: "stepCount"): "2026-11-23",
        MetricID(rawValue: "bodyMass"): "2026-11-20",
    ]))
    #expect(notice.detail.english.contains("read only recent history: Heart rate, Weight from 2026-11-20; Step count from 2026-11-23. Nothing earlier"))
}

@Test func manyTypesLimitedFromOneDayAreCounted() throws {
    let metrics = ["heartRate", "stepCount", "bodyMass", "activeEnergyBurned"]
    let notice = try #require(StatusNotices.limitedHistoryNotice(
        Dictionary(uniqueKeysWithValues: metrics.map { (MetricID(rawValue: $0), "2026-11-21") })
    ))
    #expect(notice.detail.english.contains("read only recent history: 4 types from 2026-11-21. Nothing earlier"))
}

/// #254, Codex round 5: a limit on the blood-pressure pairing alone names the
/// pairings, not the systolic and diastolic readings, which still export in full.
@Test func aPairingOnlyLimitNamesThePairings() throws {
    let notice = try #require(StatusNotices.limitedHistoryNotice([MetricID(rawValue: "blood_pressure"): "2026-11-20"]))
    #expect(notice.detail.english.contains("read only recent history: Blood pressure pairings from 2026-11-20. Nothing earlier"))
}
