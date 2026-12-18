// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain
import CoreTemporal
import CorrectnessEngine
import EnginePorts
import Foundation
import MetricCatalog
import SinkLocalFile
import TestSupport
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

private func lateEveningSteps() -> SampleRecord {
    // 23:30 on 2026-01-15 in Los Angeles.
    SampleRecord(
        key: RecordKey(uuid: "b0000000-0000-4000-8000-000000000001"),
        metric: MetricCatalog.stepCount.id,
        start: "2026-01-16T07:30:00Z",
        end: "2026-01-16T07:40:00Z",
        timeZoneOffsetMinutes: -480,
        timeZoneSource: .unknown,
        value: 500,
        unit: CanonicalUnit(symbol: "count"),
        observedAt: "2026-01-16T08:00:00Z"
    )
}

/// The census is keyed by the same local day, so a reconcile reading that day's
/// observations compares like with like.
@Test func aPagesCensusUsesTheLocalDayItWasReadIn() {
    let page = SamplePage(
        samples: [lateEveningSteps()], tombstones: [], metric: MetricCatalog.stepCount.id,
        anchorBlob: Data(), observedThrough: Date(timeIntervalSince1970: 0), dayContext: losAngeles
    )
    #expect(page.censusKeys.map(\.day) == ["2026-01-15"])
}

/// Records which days the engine asks HealthKit statistics for.
private actor RecordingStatistics: StatisticsSource {
    private(set) var askedDays: [String] = []
    func dailyBucket(metric: MetricID, day: String) async throws -> AggregateRecord? {
        askedDays.append(day)
        return nil
    }
}

/// End to end: the engine asks for the evening's local day's total, not the UTC day's.
@Test func anEveningSampleAsksForItsLocalDaysTotal() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("ohe-localday-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let out = root.appendingPathComponent("out")
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let metric = MetricCatalog.stepCount.id
    let statistics = RecordingStatistics()
    let outcome = try await ExportRun(
        source: FixtureSource(pages: [SamplePage(
            samples: [lateEveningSteps()], tombstones: [], metric: metric,
            anchorBlob: Data([0x01]), observedThrough: Date(timeIntervalSince1970: 0),
            dayContext: losAngeles
        )]),
        destination: .testing(LocalFileSink(directory: out)),
        store: MemoryStateStore(),
        metric: metric,
        scratchDirectory: root.appendingPathComponent("scratch"),
        envelope: testEnvelope(),
        temporal: losAngeles,
        statistics: statistics,
        scope: try DestinationExportScope(
            destinationID: "local-file",
            metrics: [metric],
            startInclusive: try #require(ISO8601DateFormatter().date(from: "2026-01-01T00:00:00Z"))
        )
    ).run()
    #expect(outcome.kind == .success, "\(outcome)")
    #expect(await statistics.askedDays == ["2026-01-15"])
}
