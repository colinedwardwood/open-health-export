// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreTemporal
import Foundation
import Testing

private let losAngeles = TemporalContext(
    timeZoneIdentifier: "America/Los_Angeles",
    localeIdentifier: "en_US_POSIX",
    tzDatabaseVersion: "test"
)

/// #223: a sample at 23:30 local in UTC-8 belongs to that local day, which is the day
/// Health shows, even though it is already the next day in UTC.
@Test func aLateEveningSampleLandsInItsLocalDay() throws {
    // 2026-01-15 23:30 in Los Angeles (PST, UTC-8) is 2026-01-16 07:30 UTC.
    let sample = try #require(ISO8601DateFormatter().date(from: "2026-01-16T07:30:00Z"))
    #expect(DayBucket.containing(sample, context: losAngeles).isoDay == "2026-01-15")
    #expect(DayBucket.containing(sample, context: .utc).isoDay == "2026-01-16")
    let bounds = try #require(BucketKey.boundsP1D(day: "2026-01-15", context: losAngeles))
    #expect(bounds.bucketStart == "2026-01-15T08:00:00.000Z")
    #expect(bounds.bucketEnd == "2026-01-16T08:00:00.000Z")
}

@Test func theDeviceContextUsesTheDevicesTimeZone() {
    #expect(TemporalContext.deviceHost.timeZoneIdentifier == TimeZone.current.identifier)
    #expect(TemporalContext.deviceHost.tzDatabaseVersion == TemporalContext.hostTzDatabaseVersion)
}
