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

private func zone(_ identifier: String) -> TemporalContext {
    TemporalContext(timeZoneIdentifier: identifier, localeIdentifier: "en_US_POSIX", tzDatabaseVersion: "test")
}

private let steps = MetricCatalog.stepCount.id

/// 23:30 on 2026-01-15 in Los Angeles, which is 16:30 on 2026-01-16 in Tokyo.
private func eveningSteps() -> SampleRecord {
    SampleRecord(
        key: RecordKey(uuid: "c0000000-0000-4000-8000-000000000241"),
        metric: steps,
        start: "2026-01-16T07:30:00Z",
        end: "2026-01-16T07:40:00Z",
        timeZoneOffsetMinutes: -480,
        timeZoneSource: .unknown,
        value: 500,
        unit: CanonicalUnit(symbol: "count"),
        observedAt: "2026-01-16T08:00:00Z"
    )
}

private func exportRun(
    in context: TemporalContext,
    store: any StateStore,
    out: URL,
    scratch: URL
) -> ExportRun {
    ExportRun(
        source: FixtureSource(pages: [SamplePage(
            samples: [eveningSteps()], tombstones: [], metric: steps,
            anchorBlob: Data([0x01]), observedThrough: Date(timeIntervalSince1970: 0),
            dayContext: context
        )]),
        destination: .testing(LocalFileSink(directory: out)),
        store: store,
        metric: steps,
        scratchDirectory: scratch,
        envelope: testEnvelope(),
        temporal: context
    )
}

/// A fresh directory for one test, removed afterwards.
private func withTempRoot(_ body: (URL) async throws -> Void) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ohe-repin-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try await body(root)
}

private func ndjsonLines(in directory: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        .filter { $0.pathExtension == "ndjson" }
        .flatMap { try String(contentsOf: $0, encoding: .utf8).split(separator: "\n").map(String.init) }
}

/// Fills every kind of day-labelled state, a queue gap, and a queued batch that must
/// survive.
private func seedDayLabels(_ store: any StateStore, queuedPayload: URL) async throws {
    try await store.transact { tx in
        _ = try tx.pinDayZone("America/Los_Angeles")
        try tx.upsertCensus(CensusRow(metric: steps, day: "2026-01-15", sampleCount: 1, digest: "d"))
        try tx.markDirty(metric: steps, day: "2026-01-15")
        try tx.upsertEmittedIndex(EmittedIndexRow(
            uuid: "c0000000-0000-4000-8000-000000000241", metric: steps, day: "2026-01-15",
            digest: "d", batchID: BatchID(rawValue: "earlier")
        ))
        try tx.upsertBackfillCheckpoint(jobID: "backfill", bytes: Data("2026-01-15".utf8))
        try tx.upsertIndexHorizonDay("2026-01-15")
        try tx.clampVerifiedThroughDay(metric: steps, horizonDay: "2026-01-15")
        try tx.saveCurrentDaySent(destinationID: "mqtt", metric: steps, day: "2026-01-15")
        try tx.enqueuePending(PendingBatch(
            id: BatchID(rawValue: "queued"),
            payloadURL: queuedPayload.path,
            expectedRecords: 1,
            metric: steps,
            rangeStartDay: "2026-01-15",
            rangeEndDay: "2026-01-15",
            rangeTimeZone: "America/Los_Angeles"
        ))
        let lost = PendingBatch(
            id: BatchID(rawValue: "lost"),
            payloadURL: queuedPayload.path + ".lost",
            expectedRecords: 1,
            metric: steps,
            rangeStartDay: "2026-01-14",
            rangeEndDay: "2026-01-14",
            rangeTimeZone: "America/Los_Angeles"
        )
        try tx.enqueuePending(lost)
        try tx.evict(lost.id, recording: GapRecord(evicting: lost, rangeDescription: "queue_eviction:2026-01-14:2026-01-14"))
    }
}

private struct DayLabelState: Equatable {
    var census: [String]
    var dirty: [String]
    var emitted: Int
    var checkpoint: Data?
    var horizon: String?
    var verified: String?
    var currentDay: String?
    var hasCursor: Bool
    var gaps: Int
    var queuedZones: [String?]
    var pinned: String
    var lastLedger: String?
}

private func dayLabelState(_ store: any StateStore) async throws -> DayLabelState {
    try await store.transact { tx in
        DayLabelState(
            census: try tx.loadCensusDays(metric: steps),
            dirty: try tx.dirtyDays(metric: steps),
            emitted: try tx.emittedIndexRowCount(),
            checkpoint: try tx.loadBackfillCheckpoint(jobID: "backfill"),
            horizon: try tx.loadIndexHorizonDay(),
            verified: try tx.loadVerifiedThroughDay(metric: steps),
            currentDay: try tx.loadCurrentDaySent(destinationID: "mqtt", metric: steps),
            hasCursor: try tx.loadCursor(metric: steps) != nil,
            gaps: try tx.loadGaps().count,
            queuedZones: try tx.pendingBatches().map(\.rangeTimeZone),
            pinned: try tx.pinDayZone("UTC"),
            lastLedger: try tx.loadLedger().last?.outcomeKind
        )
    }
}

/// #241: re-pinning clears every bare day label in both stores and keeps the queue.
@Test(arguments: ["memory", "sqlite"])
func aRepinClearsEveryDayLabelAndKeepsTheQueue(kind: String) async throws {
    try await withTempRoot { root in
        let payload = root.appendingPathComponent("queued.ndjson")
        try Data("{}\n".utf8).write(to: payload)
        let store: any StateStore = kind == "memory"
            ? MemoryStateStore()
            : try SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
        try await seedDayLabels(store, queuedPayload: payload)

        #expect(try await store.transact { try $0.loadGaps().count } == 1)
        #expect(try await DayZone.repin(store: store, to: "Asia/Tokyo", metrics: [steps], atEpoch: 1))
        // A queued batch keeps the zone it recorded, so it still goes out as it is. A
        // gap would be rebuilt in its old zone, so it goes: the re-pin owes the whole
        // history again, which covers it.
        #expect(try await dayLabelState(store) == DayLabelState(
            census: [], dirty: [], emitted: 0, checkpoint: nil, horizon: nil, verified: nil,
            currentDay: nil, hasCursor: false, gaps: 0, queuedZones: ["America/Los_Angeles"],
            pinned: "Asia/Tokyo", lastLedger: "day_zone_repinned"
        ))
        // Already pinned there: nothing changes and nothing is logged again.
        let before = try await store.transact { try $0.loadLedger().map(\.outcomeKind) }
        #expect(before == ["day_zone_repinned"])
        #expect(try await DayZone.repin(store: store, to: "Asia/Tokyo", metrics: [steps], atEpoch: 2) == false)
        #expect(try await store.transact { try $0.loadLedger().map(\.outcomeKind) } == before)
    }
}

/// #241 acceptance: after a move from Los Angeles to Tokyo, the next run sends the
/// sample again under its own UUID in its Tokyo day, and tombstones nothing.
@Test func afterARepinTheNextRunResendsInTheNewZoneWithoutTombstones() async throws {
    try await withTempRoot { root in
        let before = root.appendingPathComponent("before")
        let after = root.appendingPathComponent("after")
        for dir in [before, after] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let store = MemoryStateStore()
        let losAngeles = zone("America/Los_Angeles")
        let tokyo = zone("Asia/Tokyo")
        _ = try await DayZone.context(store: store, current: losAngeles.timeZoneIdentifier)
        let first = try await exportRun(in: losAngeles, store: store, out: before, scratch: root.appendingPathComponent("s1")).run()
        #expect(first.kind == .success, "\(first)")
        #expect(try store.transaction.loadCensusDays(metric: steps) == ["2026-01-15"])

        #expect(try await DayZone.repin(store: store, to: tokyo.timeZoneIdentifier, metrics: [steps], atEpoch: 1))
        let second = try await exportRun(in: tokyo, store: store, out: after, scratch: root.appendingPathComponent("s2")).run()

        #expect(second.kind == .success, "\(second)")
        #expect(try store.transaction.loadCensusDays(metric: steps) == ["2026-01-16"])
        #expect(try store.transaction.loadEmittedIndex(uuid: eveningSteps().key.uuid)?.day == "2026-01-16")
        let lines = try ndjsonLines(in: after)
        #expect(lines.contains { $0.contains(eveningSteps().key.uuid) })
        #expect(!lines.contains { $0.contains("\"kind\":\"tombstone\"") })
    }
}

/// #241: a run built in the old zone that waited behind the re-pin writes nothing:
/// its day labels would be the ones the store just forgot.
@Test func aRunBuiltInTheOldZoneEndsQuietlyAfterARepin() async throws {
    try await withTempRoot { root in
        let out = root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let store = MemoryStateStore()
        _ = try await DayZone.context(store: store, current: "America/Los_Angeles")
        #expect(try await DayZone.repin(store: store, to: "Asia/Tokyo", metrics: [steps], atEpoch: 1))

        let stale = try await exportRun(
            in: zone("America/Los_Angeles"), store: store, out: out, scratch: root.appendingPathComponent("s")
        ).run()

        #expect(stale.kind == .successNothingDue)
        #expect(try store.transaction.loadCensusDays(metric: steps).isEmpty)
        #expect(try ndjsonLines(in: out).isEmpty)
    }
}

/// A zone this host's database does not know is refused before anything is cleared.
@Test func aRepinToAnUnknownZoneChangesNothing() async throws {
    let store = MemoryStateStore()
    _ = try await DayZone.context(store: store, current: "America/Los_Angeles")
    try await store.transact {
        try $0.upsertCensus(CensusRow(metric: steps, day: "2026-01-15", sampleCount: 1, digest: "d"))
    }
    await #expect(throws: DayZoneError.unknownZone) {
        try await DayZone.repin(store: store, to: "Nowhere/Atlantis", metrics: [steps], atEpoch: 1)
    }
    #expect(try store.transaction.loadCensusDays(metric: steps) == ["2026-01-15"])
    #expect(try store.transaction.pinDayZone("UTC") == "America/Los_Angeles")
}

/// Re-pins the store the first time it is asked for a day, as a person tapping the
/// Settings action while a backfill runs would.
private actor RepinningProcessor: BackfillChunkProcessor {
    let store: any StateStore
    let checkpointURL: URL
    private var calls = 0

    init(store: any StateStore, checkpointURL: URL) {
        self.store = store
        self.checkpointURL = checkpointURL
    }

    func process(metric: MetricID, days: [String], mode: BackfillMode) async throws -> BackfillChunkResult {
        calls += 1
        if calls == 1 {
            let url = checkpointURL
            try await DayZone.repin(store: store, to: "Asia/Tokyo", metrics: [steps], atEpoch: 1) {
                try FileManager.default.removeItem(at: url)
            }
        }
        return BackfillChunkResult(samplesRead: 1, batchesEnqueued: 1)
    }
}

/// #241: a backfill a re-pin overtakes stops at its next checkpoint write, instead of
/// writing its old-zone checkpoint back after the re-pin cleared it.
@Test func aBackfillOvertakenByARepinStopsWithoutRestoringItsCheckpoint() async throws {
    try await withTempRoot { root in
        let url = root.appendingPathComponent("backfill-raw.json")
        let store = MemoryStateStore()
        _ = try await DayZone.context(store: store, current: "America/Los_Angeles")
        let job = BackfillJob(
            checkpointURL: url,
            processor: RepinningProcessor(store: store, checkpointURL: url),
            clock: FrozenClock(instant: Date(timeIntervalSince1970: 1)),
            store: store,
            dayZone: "America/Los_Angeles"
        )
        try await job.create(try BackfillCheckpoint(
            jobID: "repin-overtakes-backfill",
            createdAt: "2026-01-16T00:00:00Z",
            hostModel: "test-host",
            plan: BackfillPlan(
                windowStartDay: "2026-01-14",
                windowEndDay: "2026-01-15",
                mode: .raw,
                metrics: [steps],
                destinations: ["local-file"]
            )
        ))

        await #expect(throws: DayZoneError.movedSinceStart) { _ = try await job.run() }
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(try store.transaction.loadBackfillCheckpoint(jobID: "repin-overtakes-backfill") == nil)
    }
}

private struct ClearingFailed: Error {}

/// #241: the store change is the re-pin's last step, so a failure before it leaves the
/// old zone pinned and every label in place, and trying again does the whole re-pin.
@Test func aRepinThatFailsBeforeItsStoreChangeCanBeRetried() async throws {
    let store = MemoryStateStore()
    _ = try await DayZone.context(store: store, current: "America/Los_Angeles")
    try await store.transact {
        try $0.upsertCensus(CensusRow(metric: steps, day: "2026-01-15", sampleCount: 1, digest: "d"))
    }
    await #expect(throws: ClearingFailed.self) {
        try await DayZone.repin(store: store, to: "Asia/Tokyo", metrics: [steps], atEpoch: 1) {
            throw ClearingFailed()
        }
    }
    #expect(try store.transaction.pinDayZone("UTC") == "America/Los_Angeles")
    #expect(try store.transaction.loadCensusDays(metric: steps) == ["2026-01-15"])

    #expect(try await DayZone.repin(store: store, to: "Asia/Tokyo", metrics: [steps], atEpoch: 2))
    #expect(try store.transaction.pinDayZone("UTC") == "Asia/Tokyo")
    #expect(try store.transaction.loadCensusDays(metric: steps).isEmpty)
}

/// The same for a store that has labels but no pin yet, from before #240: checking the
/// pin pins UTC, the zone those labels were written in, never the new zone, so a failed
/// re-pin leaves labels and pin agreeing and the retry still does the whole re-pin.
@Test func aFailedRepinOfAnUnpinnedStorePinsItsLabelsZoneAndCanBeRetried() async throws {
    let store = MemoryStateStore()
    try await store.transact {
        try $0.upsertCensus(CensusRow(metric: steps, day: "2026-01-15", sampleCount: 1, digest: "d"))
    }
    await #expect(throws: ClearingFailed.self) {
        try await DayZone.repin(store: store, to: "Asia/Tokyo", metrics: [steps], atEpoch: 1) {
            throw ClearingFailed()
        }
    }
    #expect(try store.transaction.pinDayZone("Asia/Tokyo") == "UTC")
    #expect(try store.transaction.loadCensusDays(metric: steps) == ["2026-01-15"])

    #expect(try await DayZone.repin(store: store, to: "Asia/Tokyo", metrics: [steps], atEpoch: 2))
    #expect(try store.transaction.pinDayZone("UTC") == "Asia/Tokyo")
    #expect(try store.transaction.loadCensusDays(metric: steps).isEmpty)
}

/// A re-pin between a backfill's `create` and its `run` removed the checkpoint it would
/// load, and the job reports the zone change rather than a missing file.
@Test func aBackfillRepinnedBeforeItRunsReportsTheZoneChange() async throws {
    try await withTempRoot { root in
        let url = root.appendingPathComponent("backfill-aggregate.json")
        let store = MemoryStateStore()
        _ = try await DayZone.context(store: store, current: "America/Los_Angeles")
        let job = BackfillJob(
            checkpointURL: url,
            processor: RepinningProcessor(store: store, checkpointURL: url),
            clock: FrozenClock(instant: Date(timeIntervalSince1970: 1)),
            store: store,
            dayZone: "America/Los_Angeles"
        )
        try await job.create(try BackfillCheckpoint(
            jobID: "repin-before-run",
            createdAt: "2026-01-16T00:00:00Z",
            hostModel: "test-host",
            plan: BackfillPlan(
                windowStartDay: "2026-01-15",
                windowEndDay: "2026-01-15",
                mode: .aggregateOnly,
                metrics: [steps],
                destinations: ["local-file"]
            )
        ))
        try await DayZone.repin(store: store, to: "Asia/Tokyo", metrics: [steps], atEpoch: 1) {
            try FileManager.default.removeItem(at: url)
        }

        await #expect(throws: DayZoneError.movedSinceStart) { _ = try await job.run() }
    }
}
