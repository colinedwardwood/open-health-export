// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain
import CoreTemporal
import CorrectnessEngine
import DestinationTrust
import EnginePorts
import Foundation
import MetricCatalog
import SinkLocalFile
import TestSupport
import Testing
import WireFormat

private struct PinnedClock: Clock {
    let date: Date
    func now() -> Date { date }
}

/// A file destination that, like Home Assistant, shows today's total live.
private struct LiveDaySink: DestinationSink {
    let files: LocalFileSink
    var showsCurrentDay: Bool { true }
    func send(fileHandle: String, idempotencyKey: BatchID) async throws -> DeliveryReceipt {
        try await files.send(fileHandle: fileHandle, idempotencyKey: idempotencyKey)
    }
}

/// A live destination that takes the batch but couldn't show today, or fails outright.
private struct UnshownLiveSink: DestinationSink {
    let files: LocalFileSink
    let fails: Bool
    var showsCurrentDay: Bool { true }
    func send(fileHandle: String, idempotencyKey: BatchID) async throws -> DeliveryReceipt {
        if fails { throw DestinationSendError.destinationUnreachable }
        var receipt = try await files.send(fileHandle: fileHandle, idempotencyKey: idempotencyKey)
        receipt.currentDayShown = false
        return receipt
    }
}

private actor NoStatistics: StatisticsSource {
    func dailyBucket(metric _: MetricID, day _: String) async throws -> AggregateRecord? { nil }
}

private let pinnedNow = Date(timeIntervalSince1970: 1_797_000_000)
private let today = TemporalContext.utc.day(of: pinnedNow)

/// Health's total for today, as the statistics query reports it.
private actor TodaysTotal: StatisticsSource {
    func dailyBucket(metric: MetricID, day: String) async throws -> AggregateRecord? {
        guard var record = AggregateDrain.planDay(
            metric: metric, day: day, samples: [], context: .utc, emitSeq: 1,
            computedAt: "2026-12-11T12:00:00Z", observedAt: "2026-12-11T12:00:00Z", now: pinnedNow
        )?.record else { return nil }
        record.computation = .healthKitStatisticsCollectionQuery
        record.value = 4321
        record.sampleCount = 7
        return record
    }
}

private func emptyRun(
    sink: any DestinationSink,
    store: any StateStore,
    root: URL,
    statistics: any StatisticsSource = NoStatistics(),
    metric: MetricID = MetricCatalog.stepCount.id,
    samples: [SampleRecord] = [],
    observations: (any DayObservationSource)? = nil
) async throws -> RunOutcome {
    try await ExportRun(
        source: FixtureSource(pages: [SamplePage(
            samples: samples, tombstones: [], metric: metric,
            anchorBlob: Data([0x01]), observedThrough: pinnedNow
        )]),
        destination: .testing(sink),
        store: store,
        metric: metric,
        scratchDirectory: root.appendingPathComponent("scratch"),
        envelope: testEnvelope(),
        clock: PinnedClock(date: pinnedNow),
        temporal: .utc,
        statistics: statistics,
        observations: observations
    ).run()
}

private func batchFiles(_ directory: URL) throws -> [URL] {
    try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        .filter { $0.pathExtension == "ndjson" }
}

/// #204: a new day with no samples yet still reaches a live-state destination, as an
/// empty bucket that Home Assistant shows as 0 rather than yesterday's total. Only once.
@Test func aNewDayWithNoSamplesOpensTodayForALiveDestination() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ohe-today-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let out = root.appendingPathComponent("out")
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let store = MemoryStateStore()
    let sink = LiveDaySink(files: LocalFileSink(directory: out))

    let first = try await emptyRun(sink: sink, store: store, root: root)
    #expect(first.kind == .success, "\(first)")
    let batch = try Data(contentsOf: try #require(try batchFiles(out).first))
    let messages = try HAPublishPlan.messages(
        afterBatch: batch,
        configuration: try HADiscoveryConfiguration(
            exporterId: "6b1c2d3e",
            productName: "P",
            softwareVersion: "1",
            metrics: [MetricCatalog.stepCount.id]
        ),
        now: pinnedNow
    )
    let state = try #require(messages.first { !$0.retain })
    let object = try #require(try JSONSerialization.jsonObject(with: state.payload) as? [String: Any])
    #expect((object["value"] as? NSNumber)?.doubleValue == 0)

    let second = try await emptyRun(sink: sink, store: store, root: root)
    #expect(second.kind == .successNothingDue, "\(second)")
    #expect(try batchFiles(out).count == 1)
}

/// Destinations that don't show today live keep "nothing due" for an empty read.
@Test func anEmptyReadStaysNothingDueForOtherDestinations() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ohe-today-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let out = root.appendingPathComponent("out")
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let outcome = try await emptyRun(sink: LocalFileSink(directory: out), store: MemoryStateStore(), root: root)
    #expect(outcome.kind == .successNothingDue, "\(outcome)")
    #expect(try batchFiles(out).isEmpty)
}

/// #204: a live destination added after today's total already went to another one still
/// receives it on its first run, with no new sample, so Home Assistant isn't left empty.
@Test func aLiveDestinationAddedLaterIsSentTodaysTotal() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ohe-today-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let files = root.appendingPathComponent("files")
    let live = root.appendingPathComponent("live")
    for directory in [files, live] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    let store = MemoryStateStore()
    let statistics = TodaysTotal()
    // Today's total goes to the file destination first, while it is the only one.
    try await store.transact { try $0.markDirty(metric: MetricCatalog.stepCount.id, day: today) }
    _ = try await ExportRun(
        source: FixtureSource(pages: [SamplePage(
            samples: [], tombstones: [], metric: MetricCatalog.stepCount.id,
            anchorBlob: Data([0x01]), observedThrough: pinnedNow
        )]),
        destination: .testing(LocalFileSink(directory: files)),
        store: store,
        metric: MetricCatalog.stepCount.id,
        scratchDirectory: root.appendingPathComponent("scratch"),
        envelope: testEnvelope(),
        clock: PinnedClock(date: pinnedNow),
        temporal: .utc,
        statistics: statistics
    ).run()
    #expect(try batchFiles(files).count == 1)

    let outcome = try await emptyRun(
        sink: LiveDaySink(files: LocalFileSink(directory: live)), store: store, root: root, statistics: statistics
    )
    #expect(outcome.kind == .success, "\(outcome)")
    let batch = try Data(contentsOf: try #require(try batchFiles(live).first))
    #expect(String(decoding: batch, as: UTF8.self).contains("\"value\":4321"))
}

/// A live destination whose scope left the metric out isn't recorded as sent today, so
/// enabling the metric for it later that day still sends today's total.
@Test func aLiveDestinationOutOfScopeIsNotMarkedSent() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ohe-today-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let files = root.appendingPathComponent("files")
    let live = root.appendingPathComponent("live")
    for directory in [files, live] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    let metric = MetricCatalog.stepCount.id
    let store = MemoryStateStore()
    let statistics = TodaysTotal()
    let since = Date(timeIntervalSince1970: 0)
    func run(liveMetrics: Set<MetricID>) async throws -> RunOutcome {
        try await ExportRun(
            source: FixtureSource(pages: [SamplePage(
                samples: [], tombstones: [], metric: metric,
                anchorBlob: Data([0x01]), observedThrough: pinnedNow
            )]),
            destination: .testing(LocalFileSink(directory: files)),
            store: store,
            metric: metric,
            scratchDirectory: root.appendingPathComponent("scratch"),
            envelope: testEnvelope(),
            clock: PinnedClock(date: pinnedNow),
            temporal: .utc,
            statistics: statistics,
            destinations: [
                RunDestination(
                    id: "files",
                    destination: .testing(LocalFileSink(directory: files)),
                    scope: try DestinationExportScope(destinationID: "files", metrics: [metric], startInclusive: since)
                ),
                RunDestination(
                    id: "live",
                    destination: .testing(LiveDaySink(files: LocalFileSink(directory: live))),
                    scope: try DestinationExportScope(destinationID: "live", metrics: liveMetrics, startInclusive: since)
                ),
            ]
        ).run()
    }
    try await store.transact { try $0.markDirty(metric: metric, day: today) }
    _ = try await run(liveMetrics: [MetricCatalog.heartRate.id])
    #expect(try batchFiles(live).isEmpty)
    let recorded = try await store.transact { try $0.loadCurrentDaySent(destinationID: "live", metric: metric) }
    #expect(recorded == nil)

    _ = try await run(liveMetrics: [metric, MetricCatalog.heartRate.id])
    let batch = try Data(contentsOf: try #require(try batchFiles(live).first))
    #expect(String(decoding: batch, as: UTF8.self).contains("\"value\":4321"))
}

/// #204: today is recorded as sent only once a live destination has shown it. A failed
/// delivery, or a Home Assistant publish that didn't land, leaves it owed.
@Test(arguments: [false, true])
func todayStaysOwedUntilALiveDestinationShowsIt(deliveryFails: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ohe-today-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let out = root.appendingPathComponent("out")
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let store = MemoryStateStore()
    let sink = UnshownLiveSink(files: LocalFileSink(directory: out), fails: deliveryFails)
    let statistics = TodaysTotal()
    try await store.transact { try $0.markDirty(metric: MetricCatalog.stepCount.id, day: today) }

    _ = try await emptyRun(sink: sink, store: store, root: root, statistics: statistics)
    let recorded = try await store.transact {
        try $0.loadCurrentDaySent(destinationID: "local-file", metric: MetricCatalog.stepCount.id)
    }
    #expect(recorded == nil)

    let shown = LiveDaySink(files: LocalFileSink(directory: out))
    let retry = try await emptyRun(sink: shown, store: store, root: root, statistics: statistics)
    #expect(retry.kind == .success, "\(retry)")
    let batches = try batchFiles(out)
    #expect(batches.count == (deliveryFails ? 1 : 2))
    let sent = try batches.map { String(decoding: try Data(contentsOf: $0), as: UTF8.self) }
    #expect(sent.allSatisfy { $0.contains("\"value\":4321") })

    // Shown once, today is settled: a retry queue that later drains the first batch
    // doesn't need to record it, and the next run sends nothing more.
    let settled = try await store.transact {
        try $0.loadCurrentDaySent(destinationID: "local-file", metric: MetricCatalog.stepCount.id)
    }
    #expect(settled == today)
    _ = try await emptyRun(sink: shown, store: store, root: root, statistics: statistics)
    #expect(try batchFiles(out).count == batches.count)
}

/// #204: a local-fold total (heart rate) whose Home Assistant publish failed is sent
/// again on the next run even with no new sample, recomputed from the full-day read
/// every production run passes.
@Test func aLocalFoldTotalIsResentAfterAnUnshownPublish() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ohe-today-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let out = root.appendingPathComponent("out")
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let metric = MetricCatalog.heartRate.id
    let sample = SampleRecord(
        key: RecordKey(uuid: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"),
        metric: metric,
        start: "\(today)T10:00:00Z",
        end: "\(today)T10:00:00Z",
        timeZoneOffsetMinutes: 0,
        timeZoneSource: .unknown,
        value: 72,
        unit: MetricCatalog.heartRate.canonicalUnit,
        observedAt: "\(today)T10:00:00Z"
    )
    let observations = FixtureDays(byDay: [today: [sample]])
    let store = MemoryStateStore()

    _ = try await emptyRun(
        sink: UnshownLiveSink(files: LocalFileSink(directory: out), fails: false),
        store: store, root: root, metric: metric, samples: [sample], observations: observations
    )
    #expect(try batchFiles(out).count == 1)

    let retry = try await emptyRun(
        sink: LiveDaySink(files: LocalFileSink(directory: out)),
        store: store, root: root, metric: metric, observations: observations
    )
    #expect(retry.kind == .success, "\(retry)")
    let batches = try batchFiles(out)
    #expect(batches.count == 2)
    let sent = try batches.map { String(decoding: try Data(contentsOf: $0), as: UTF8.self) }
    #expect(sent.allSatisfy { $0.contains("\"value\":72") })

    let settled = try await emptyRun(
        sink: LiveDaySink(files: LocalFileSink(directory: out)),
        store: store, root: root, metric: metric, observations: observations
    )
    #expect(settled.kind == .successNothingDue, "\(settled)")
}

/// A live destination whose scope starts after today gets no records from the batch, so
/// it isn't recorded as sent today.
@Test func aLiveDestinationThatGotNoRecordsIsNotMarkedSent() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ohe-today-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let files = root.appendingPathComponent("files")
    let live = root.appendingPathComponent("live")
    for directory in [files, live] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    let metric = MetricCatalog.stepCount.id
    let store = MemoryStateStore()
    try await store.transact { try $0.markDirty(metric: metric, day: today) }
    _ = try await ExportRun(
        source: FixtureSource(pages: [SamplePage(
            samples: [], tombstones: [], metric: metric,
            anchorBlob: Data([0x01]), observedThrough: pinnedNow
        )]),
        destination: .testing(LocalFileSink(directory: files)),
        store: store,
        metric: metric,
        scratchDirectory: root.appendingPathComponent("scratch"),
        envelope: testEnvelope(),
        clock: PinnedClock(date: pinnedNow),
        temporal: .utc,
        statistics: TodaysTotal(),
        destinations: [
            RunDestination(
                id: "files",
                destination: .testing(LocalFileSink(directory: files)),
                scope: try DestinationExportScope(
                    destinationID: "files", metrics: [metric], startInclusive: Date(timeIntervalSince1970: 0)
                )
            ),
            RunDestination(
                id: "live",
                destination: .testing(LiveDaySink(files: LocalFileSink(directory: live))),
                scope: try DestinationExportScope(
                    destinationID: "live", metrics: [metric], startInclusive: pinnedNow.addingTimeInterval(86400)
                )
            ),
        ]
    ).run()
    #expect(try batchFiles(files).count == 1)
    #expect(try batchFiles(live).isEmpty)
    let recorded = try await store.transact { try $0.loadCurrentDaySent(destinationID: "live", metric: metric) }
    #expect(recorded == nil)
}
