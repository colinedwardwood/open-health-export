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

private actor NoStatistics: StatisticsSource {
    func dailyBucket(metric _: MetricID, day _: String) async throws -> AggregateRecord? { nil }
}

private let pinnedNow = Date(timeIntervalSince1970: 1_797_000_000) // 2026-12-12T12:00:00Z

private func emptyRun(
    sink: any DestinationSink,
    store: any StateStore,
    root: URL
) async throws -> RunOutcome {
    let metric = MetricCatalog.stepCount.id
    return try await ExportRun(
        source: FixtureSource(pages: [SamplePage(
            samples: [], tombstones: [], metric: metric,
            anchorBlob: Data([0x01]), observedThrough: pinnedNow
        )]),
        destination: .testing(sink),
        store: store,
        metric: metric,
        scratchDirectory: root.appendingPathComponent("scratch"),
        envelope: testEnvelope(),
        clock: PinnedClock(date: pinnedNow),
        temporal: .utc,
        statistics: NoStatistics()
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
