// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain
import EnginePorts
import Foundation
import MetricCatalog
import StorageSQLite
import TestSupport
import Testing


/// #215: removing a destination drops what it is still owed. A batch nobody else is
/// owed goes with it; one another destination still needs stays, and so does one
/// already delivered to the removed destination.
@Test(arguments: ["sqlite", "memory"])
func purgeDeliveriesReleasesOnlyBatchesNobodyElseIsOwed(kind: String) async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("ohe-purge-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store: any StateStore = kind == "sqlite"
        ? try SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
        : MemoryStateStore()
    let mqtt = DestinationID(rawValue: "mqtt")
    let https = DestinationID(rawValue: "https")
    let (alone, aloneTo) = try owedFanoutBatch("alone", to: ["mqtt"], metric: MetricCatalog.heartRate.id)
    let (shared, sharedTo) = try owedFanoutBatch("shared", to: ["mqtt", "https"], metric: MetricCatalog.heartRate.id)
    let (done, doneTo) = try owedFanoutBatch("done", to: ["mqtt", "https"], metric: MetricCatalog.heartRate.id)
    try await store.transact {
        try $0.enqueueFanout(alone, destinations: aloneTo)
        try $0.enqueueFanout(shared, destinations: sharedTo)
        try $0.enqueueFanout(done, destinations: doneTo)
        _ = try $0.settleDelivery(DestinationDeliveryReceipt(
            deliveryID: DeliveryID(batchID: done.id, destinationID: mqtt),
            accepted: 1
        ))
    }

    let settlement = try await store.transact { try $0.purgeDeliveries(destinationID: mqtt) }

    #expect(settlement.batchReleased)
    #expect(settlement.payloadPathsToUnlink == [alone.payloadURL])
    #expect(try await store.transact { try $0.pendingDeliveries(destinationID: mqtt, limit: 10) }.isEmpty)
    let stillOwed = try await store.transact { try $0.pendingDeliveries(destinationID: https, limit: 10) }
    #expect(stillOwed.map(\.batch.id.rawValue).sorted() == ["done", "shared"])
    #expect(try await store.transact { try $0.pendingBatches() }.map(\.id.rawValue).sorted() == ["done", "shared"])

    let again = try await store.transact { try $0.purgeDeliveries(destinationID: mqtt) }
    #expect(again == DeliverySettlement(batchReleased: false))
}
