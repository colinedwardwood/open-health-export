// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain
import CoreTemporal
@testable import CorrectnessEngine
import EnginePorts
import Foundation
import MetricCatalog
import SinkLocalFile
import StorageSQLite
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

/// The first export pins its zone; travel afterwards does not move the day boundary.
@Test func theDayZoneIsPinnedAtTheFirstExport() async throws {
    let store = MemoryStateStore()
    let first = try await DayZone.context(store: store, current: "America/Los_Angeles")
    let afterTravel = try await DayZone.context(store: store, current: "Asia/Tokyo")
    #expect(first.timeZoneIdentifier == "America/Los_Angeles")
    #expect(afterTravel.timeZoneIdentifier == "America/Los_Angeles")
    #expect(afterTravel.tzDatabaseVersion == TemporalContext.hostTzDatabaseVersion)
}

/// The pin lives in the SQLite state, and wiping that state re-pins.
@Test func theDayZonePinSurvivesInSQLiteUntilAWipe() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ohe-dayzone-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("state.sqlite").path
    _ = try await DayZone.context(store: try SQLiteStateStore(path: path), current: "America/Los_Angeles")
    let reopened = try SQLiteStateStore(path: path)
    #expect(try await DayZone.context(store: reopened, current: "Asia/Tokyo").timeZoneIdentifier == "America/Los_Angeles")
    try await reopened.wipe(atEpoch: 0)
    #expect(try await DayZone.context(store: reopened, current: "Asia/Tokyo").timeZoneIdentifier == "Asia/Tokyo")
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

/// A grant starting at local midnight covers that local day's batch (#223).
@Test func aGrantFromLocalMidnightDeliversThatLocalDay() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("ohe-localday-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let out = root.appendingPathComponent("out")
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let metric = MetricCatalog.stepCount.id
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
        scope: try DestinationExportScope(
            destinationID: "local-file",
            metrics: [metric],
            // Midnight on 15 January in Los Angeles.
            startInclusive: try #require(ISO8601DateFormatter().date(from: "2026-01-15T08:00:00Z"))
        )
    ).run()
    #expect(outcome.kind == .success, "\(outcome)")
    let files = try FileManager.default.contentsOfDirectory(at: out, includingPropertiesForKeys: nil)
        .filter { $0.pathExtension == "ndjson" }
    #expect(!files.isEmpty)
}

/// The range gate reads day labels as local days: a grant of exactly 15 January in Los
/// Angeles admits that day and refuses the days either side.
@Test func theRangeGateReadsDaysInTheExportsZone() throws {
    let metric = MetricCatalog.stepCount.id
    let formatter = ISO8601DateFormatter()
    let scope = try DestinationExportScope(
        destinationID: "local-file",
        metrics: [metric],
        startInclusive: try #require(formatter.date(from: "2026-01-15T08:00:00Z")),
        endExclusive: try #require(formatter.date(from: "2026-01-16T08:00:00Z"))
    )
    func gate(_ day: String) -> Bool {
        (try? ExportScopeGate.require(
            metric: metric, rangeStartDay: day, rangeEndDay: day, scope: scope, context: losAngeles
        )) != nil
    }
    #expect(gate("2026-01-15"))
    #expect(!gate("2026-01-14"))
    #expect(!gate("2026-01-16"))
}

private func queuedBatch(day: String, zone: String?, in root: URL) throws -> PendingBatch {
    let file = root.appendingPathComponent("queued-\(UUID().uuidString).ndjson")
    try Data("{}\n".utf8).write(to: file)
    return PendingBatch(
        id: BatchID(rawValue: "queued-\(UUID().uuidString)"),
        payloadURL: file.path,
        expectedRecords: 1,
        metric: MetricCatalog.stepCount.id,
        rangeStartDay: day,
        rangeEndDay: day,
        rangeTimeZone: zone
    )
}

/// Runs a queued batch against a grant that starts at Honolulu midnight on 15 January
/// and returns the scope refusal, if any.
private func gateRefusal(of batch: PendingBatch, in root: URL) async throws -> ExportScopeViolation? {
    let store = MemoryStateStore()
    try await store.transact { try $0.enqueuePending(batch) }
    let scope = try DestinationExportScope(
        destinationID: "local-file",
        metrics: [MetricCatalog.stepCount.id],
        startInclusive: try #require(ISO8601DateFormatter().date(from: "2026-01-15T10:00:00Z"))
    )
    let out = root.appendingPathComponent("out-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    do {
        _ = try await PendingDeliveryRunner(
            destination: .testing(LocalFileSink(directory: out)),
            store: store,
            scope: scope
        ).runOnce()
        return nil
    } catch let violation as ExportScopeViolation {
        return violation
    } catch {
        return nil
    }
}

/// Queued in Los Angeles, drained in Honolulu after the start moved to Honolulu midnight:
/// the batch's own zone puts its first two hours before the grant, so it stays queued.
@Test func aBatchKeepsItsZoneWhenThePhoneTravelsWest() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ohe-travel-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let batch = try queuedBatch(day: "2026-01-15", zone: "America/Los_Angeles", in: root)
    let refusal = try await gateRefusal(of: batch, in: root)
    #expect(refusal == .rangeBeforeStart(destinationID: "local-file", metric: MetricCatalog.stepCount.id))
}

/// Queued in Honolulu under a grant from Honolulu midnight, drained anywhere: in scope.
@Test func aBatchKeepsItsZoneWhenThePhoneTravelsEast() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ohe-travel-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let batch = try queuedBatch(day: "2026-01-15", zone: "Pacific/Honolulu", in: root)
    #expect(try await gateRefusal(of: batch, in: root) == nil)
}

/// A zone this host cannot resolve is a refusal, never a UTC guess.
@Test func aBatchWithAnUnknownZoneIsRefused() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ohe-travel-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let batch = try queuedBatch(day: "2026-01-16", zone: "Mars/Olympus_Mons", in: root)
    let refusal = try await gateRefusal(of: batch, in: root)
    #expect(refusal == .rangeDayMalformed(
        destinationID: "local-file", metric: MetricCatalog.stepCount.id,
        boundary: .rangeStart, value: "Mars/Olympus_Mons"
    ))
}

/// The SQLite queue keeps a batch's zone; rows from before the column read as nil (UTC).
@Test func theQueueStoresABatchsZone() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ohe-travel-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
    let zoned = try queuedBatch(day: "2026-01-15", zone: "America/Los_Angeles", in: root)
    let legacy = try queuedBatch(day: "2026-01-15", zone: nil, in: root)
    try await store.transact { tx in
        try tx.enqueuePending(zoned)
        try tx.enqueuePending(legacy)
    }
    let stored = try await store.transact { try $0.pendingBatches() }
    #expect(stored.map(\.rangeTimeZone) == ["America/Los_Angeles", nil])
}

/// Reconciles 15 January in Tokyo against a census written in Los Angeles, where the
/// evening steps were counted under the 15th. `observedDays` is what Health returns.
private func reconcileAfterFlyingToTokyo(
    observedDays: [String: [SampleRecord]],
    statistics: (any StatisticsSource)? = nil
) async throws -> String {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ohe-travel-\(UUID().uuidString)")
    let out = root.appendingPathComponent("out")
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let metric = MetricCatalog.stepCount.id
    let uuid = lateEveningSteps().key.uuid
    let store = MemoryStateStore()
    // Pinned to the zone the sweep runs in, so the run goes ahead: the labels below
    // are the mismatch under test, written in Los Angeles before the move.
    _ = try store.transaction.pinDayZone("Asia/Tokyo")
    try store.transaction.upsertCensus(
        CensusRow(metric: metric, day: "2026-01-15", sampleCount: 1, digest: Census.digestUUIDs([uuid]))
    )
    try store.transaction.upsertEmittedIndex(
        EmittedIndexRow(
            uuid: uuid, metric: metric, day: "2026-01-15",
            digest: Census.digestUUIDs([uuid]), batchID: BatchID(rawValue: "earlier")
        )
    )
    let tokyo = TemporalContext(
        timeZoneIdentifier: "Asia/Tokyo", localeIdentifier: "en_US_POSIX", tzDatabaseVersion: "test"
    )
    _ = try await ReconcileSweep(
        observations: FixtureDays(byDay: observedDays),
        destination: .testing(LocalFileSink(directory: out)),
        store: store,
        metric: metric,
        scratchDirectory: root.appendingPathComponent("scratch"),
        envelope: testEnvelope(),
        temporal: tokyo,
        statistics: statistics
    ).run(throughDay: "2026-01-16")
    return try FileManager.default.contentsOfDirectory(at: out, includingPropertiesForKeys: nil)
        .filter { $0.pathExtension == "ndjson" }
        .map { try String(contentsOf: $0, encoding: .utf8) }
        .joined()
}

/// In Tokyo the same steps are on the 16th. They were moved by the zone, not deleted,
/// so no tombstone goes out.
@Test func aZoneChangeDoesNotTombstoneASampleThatMovedDay() async throws {
    let payload = try await reconcileAfterFlyingToTokyo(observedDays: ["2026-01-16": [lateEveningSteps()]])
    #expect(!payload.contains("\"kind\":\"tombstone\""), "\(payload.prefix(400))")
}

/// The day the steps moved off still has its total recomputed in the same batch, so a
/// receiver adding daily totals does not count them on both days.
@Test func aSampleThatMovedDayRevisesTheDayItLeft() async throws {
    let statistics = RecordingStatistics()
    _ = try await reconcileAfterFlyingToTokyo(
        observedDays: ["2026-01-16": [lateEveningSteps()]],
        statistics: statistics
    )
    #expect(await statistics.askedDays.contains("2026-01-15"))
}

/// Gone from Health altogether: still a deletion.
@Test func aZoneChangeStillTombstonesADeletedSample() async throws {
    let payload = try await reconcileAfterFlyingToTokyo(observedDays: [:])
    #expect(payload.contains("\"kind\":\"tombstone\""))
    #expect(payload.contains(lateEveningSteps().key.uuid))
}

/// An evicted batch's gap keeps the batch's zone, through SQLite too, so its days are
/// re-read in the zone that first read them.
@Test func anEvictionGapKeepsTheBatchsZone() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ohe-travel-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
    let batch = try queuedBatch(day: "2026-01-15", zone: "America/Los_Angeles", in: root)
    try await store.transact { tx in
        try tx.enqueuePending(batch)
        try tx.evict(batch.id, recording: GapRecord(evicting: batch, rangeDescription: "queue_eviction"))
    }
    let gap = try #require(try await store.transact { try $0.loadGaps() }.first)
    #expect(gap.rangeTimeZone == "America/Los_Angeles")
    #expect(gap.rangeContext?.timeZoneIdentifier == "America/Los_Angeles")
}

/// No recorded zone reads as UTC; an unresolvable one reads as nothing.
@Test func aRecordedZoneResolvesOrRefuses() {
    #expect(TemporalContext(recordedZone: nil)?.timeZoneIdentifier == "UTC")
    #expect(TemporalContext(recordedZone: "Asia/Tokyo")?.timeZoneIdentifier == "Asia/Tokyo")
    #expect(TemporalContext(recordedZone: "Mars/Olympus_Mons") == nil)
}

/// A store from before the pin already holds UTC day labels, so upgrading pins UTC
/// rather than re-reading them as local days.
@Test func anUpgradedStorePinsTheUTCItsDaysWereWrittenIn() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ohe-dayzone-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
    try await store.transact { tx in
        try tx.upsertCensus(
            CensusRow(metric: MetricCatalog.stepCount.id, day: "2026-01-15", sampleCount: 1, digest: "d")
        )
    }
    let context = try await DayZone.context(store: store, current: "America/Los_Angeles")
    #expect(context.timeZoneIdentifier == "UTC")

    let memory = MemoryStateStore()
    try memory.transaction.upsertCensus(
        CensusRow(metric: MetricCatalog.stepCount.id, day: "2026-01-15", sampleCount: 1, digest: "d")
    )
    #expect(try await DayZone.context(store: memory, current: "America/Los_Angeles").timeZoneIdentifier == "UTC")
}
