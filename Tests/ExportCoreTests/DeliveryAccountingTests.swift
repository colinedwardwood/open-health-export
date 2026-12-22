// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import AppServices
import CoreDomain
import CorrectnessEngine
import DiagnosticBundle
import EnginePorts
import Foundation
import MetricCatalog
import StorageSQLite
import Testing
import TestSupport

private let day: TimeInterval = 24 * 60 * 60
private let now: TimeInterval = 100 * day

private func batch(_ id: String, records: Int, createdAt: TimeInterval) -> PendingBatch {
    PendingBatch(
        id: BatchID(rawValue: id),
        payloadURL: "/nonexistent/\(id).ndjson",
        expectedRecords: records,
        byteCount: 10,
        metric: MetricCatalog.heartRate.id,
        createdAtEpoch: createdAt
    )
}

/// Queues `batch` for "https" and "mqtt", then lets "https" acknowledge it, so only
/// "mqtt" is still owed it.
private func queueForBothAckedByHTTPS(_ batch: PendingBatch, on tx: any StateTransaction) throws {
    let destinations = try ["https", "mqtt"].map { id in
        BatchDestination(
            destinationID: DestinationID(rawValue: id),
            expectedRecords: batch.expectedRecords,
            scopeSnapshot: try DestinationExportScope(
                destinationID: id,
                metrics: [MetricCatalog.heartRate.id],
                startInclusive: Date(timeIntervalSince1970: 1)
            ),
            scopeDigest: "scope-\(id)"
        )
    }
    try tx.enqueueFanout(batch, destinations: destinations)
    try tx.settleDelivery(DestinationDeliveryReceipt(
        deliveryID: DeliveryID(batchID: batch.id, destinationID: DestinationID(rawValue: "https")),
        accepted: batch.expectedRecords
    ))
}

private func makeStore(_ kind: String) throws -> any StateStore {
    kind == "memory"
        ? MemoryStateStore()
        : try SQLiteStateStore(
            path: FileManager.default.temporaryDirectory
                .appendingPathComponent("ohe-120-\(UUID().uuidString).sqlite").path
        )
}

/// #120 acceptance: a forced eviction is charged to the destination still owed the
/// batch, not to the one that already has it, and the count matches the ledger rows.
@Test(arguments: ["memory", "sqlite"])
func anEvictionIsCountedAgainstTheDestinationStillOwedIt(kind: String) async throws {
    let store = try makeStore(kind)
    let evicted = try await store.transact { tx in
        try queueForBothAckedByHTTPS(batch("old", records: 3, createdAt: now - 60), on: tx)
        return try QueueAdmission.makeRoom(
            for: 10,
            on: tx,
            atEpoch: now,
            policy: QueuePolicy(cap: 15, lowWatermark: 10)
        )
    }
    #expect(evicted.map(\.id.rawValue) == ["old"])

    let ledger = try await store.transact { try $0.loadLedger() }
    let rows = ledger.filter { $0.outcomeKind == QueueAdmission.evictedOutcome }
    #expect(rows.map(\.destination) == ["mqtt"])
    #expect(rows.map(\.sampleCount) == [3])
    var mqtt = DeliveryAccount(destinationID: "mqtt")
    mqtt.evictedBatches = 1
    mqtt.evictedRecords = 3
    #expect(DeliveryAccounting.accounts(ledger: ledger, destinations: ["https", "mqtt"], nowEpoch: now) == [mqtt])
}

/// #120 acceptance: an expiry is charged the same way. A batch from before fan-out,
/// with no per-destination obligations, still names the destinations it was for.
@Test(arguments: ["memory", "sqlite"])
func anExpiryIsCountedAgainstTheDestinationStillOwedIt(kind: String) async throws {
    let store = try makeStore(kind)
    let stale = now - QueueExpiry.timeToLive - 1
    try await store.transact { tx in
        try queueForBothAckedByHTTPS(batch("fanned", records: 2, createdAt: stale), on: tx)
        try tx.enqueuePending(batch("legacy", records: 5, createdAt: stale))
    }
    let result = try await store.expirePending(nowEpoch: now, destination: "local-file,mqtt")
    #expect(result.expiredBatches == 2)

    let ledger = try await store.transact { try $0.loadLedger() }
    let rows = ledger.filter { $0.outcomeKind == QueueExpiry.expiredOutcome }
    #expect(Set(rows.map(\.destination)) == ["mqtt", "local-file,mqtt"])
    let accounts = DeliveryAccounting.accounts(
        ledger: ledger,
        destinations: ["local-file", "https", "mqtt"],
        nowEpoch: now
    )
    #expect(accounts.map(\.destinationID) == ["local-file", "mqtt"])
    #expect(accounts.map(\.expiredBatches) == [1, 2])
    #expect(accounts.map(\.expiredRecords) == [5, 7])
}

private func delivery(_ phase: String, to destination: String, at epoch: TimeInterval = now) -> EgressEntry {
    EgressEntry(
        destination: destination,
        sampleCount: 4,
        outcomeKind: "\(UUID().uuidString.lowercased()):\(phase)",
        wallTimeEpoch: epoch
    )
}

/// Delivery phases count per destination. A row a week old, a run outcome that ends
/// in `failed`, and a destination nobody asked about are all left out.
@Test func deliveryRowsCountPerDestinationWithinTheWeek() {
    let ledger = [
        delivery("attempt", to: "https"), delivery("acknowledged", to: "https"),
        delivery("attempt", to: "https"), delivery("unknown_ack", to: "https"),
        delivery("attempt", to: "https"), delivery("partial", to: "https"),
        delivery("attempt", to: "mqtt"), delivery("failed", to: "mqtt"),
        delivery("attempt", to: "mqtt", at: now - DeliveryAccounting.window),
        delivery("attempt", to: "elsewhere"),
        EgressEntry(destination: "mqtt", sampleCount: 0, outcomeKind: "run:failed", wallTimeEpoch: now),
        EgressEntry(destination: "local-device", sampleCount: 0, outcomeKind: "day_zone_repinned", wallTimeEpoch: now),
    ]
    let accounts = DeliveryAccounting.accounts(ledger: ledger, destinations: ["https", "mqtt", "companion"], nowEpoch: now)
    #expect(accounts.map(\.destinationID) == ["https", "mqtt"])
    #expect(accounts[0].line == "https: sent 3 · acknowledged 1 · unconfirmed 1 · failed 1 · evicted 0 (0 records) · expired 0 (0 records)")
    #expect(accounts[1].line == "mqtt: sent 1 · acknowledged 0 · unconfirmed 0 · failed 1 · evicted 0 (0 records) · expired 0 (0 records)")
}

/// The Diagnostics screen and the shared text carry the same delivery lines.
@Test func theDiagnosticsReportCarriesTheDeliveryLines() throws {
    var mqtt = DeliveryAccount(destinationID: "mqtt")
    mqtt.evictedBatches = 1
    mqtt.evictedRecords = 3
    let bundle = try BundleAssembler().assemble(
        header: DiagnosticHeader(
            appVersion: "1", osVersion: "26", deviceModel: "test", localeIdentifier: "en_US",
            utcOffsetMinutes: 0, generatedAt: "2026-01-01T00:00:00Z"
        ),
        events: []
    )
    let report = DiagnosticsReport.make(bundlePayload: bundle, launchIssues: [], network: [], deliveries: [mqtt])
    #expect(report.deliveryLines == [mqtt.line])
    #expect(report.text.contains("Delivery, last 7 days\n\(mqtt.line)"))
    let empty = DiagnosticsReport.make(bundlePayload: bundle, launchIssues: [], network: [])
    #expect(empty.deliveryLines == [DiagnosticsReport.noneLine])
}
