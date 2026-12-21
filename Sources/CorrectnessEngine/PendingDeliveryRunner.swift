// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain
import CoreTemporal
import DestinationTrust
import EnginePorts
import Foundation

/// Replays committed batches after a crash. Each call performs at most one transport attempt for
/// this sink, using the oldest owed delivery for this destination when fan-out rows exist,
/// otherwise the oldest unmigrated global batch.
public struct PendingDeliveryRunner: Sendable {
    public var destination: VerifiedDestination
    public var store: any StateStore
    public var destinationName: String
    public var clock: any Clock
    public var scope: DestinationExportScope?
    /// What started the run that drains this queue, for History's notes (#302).
    public var trigger: RunTrigger
    #if DEBUG
    public var faults: any ExportFaultInjector = NoExportFaults()
    #endif

    public init(
        destination: VerifiedDestination,
        store: any StateStore,
        destinationName: String = "local-file",
        clock: any Clock = SystemClock(),
        scope: DestinationExportScope? = nil,
        trigger: RunTrigger = .manual
    ) {
        self.destination = destination
        self.store = store
        self.destinationName = destinationName
        self.clock = clock
        self.scope = scope
        self.trigger = trigger
    }

    @discardableResult
    public func runOnce() async throws -> [DeliveryReceipt] {
        // #216: a live run or sweep of the batch's metric may be sending this batch
        // now. Wait for it, then look again, since it may have settled the batch. If
        // the oldest owed batch is then another metric's, start over with that one;
        // after a few such switches, stop and leave the rest to the next drain.
        for _ in 0..<Self.maxMetricSwitches {
            guard let peek = try await nextOwed() else { return [] }
            let metric = peek.batch.metric
            let receipts: [DeliveryReceipt]? = try await MetricRunGate.shared.holding(metric) {
                guard let owed = try await nextOwed() else { return [] }
                guard owed.batch.metric == metric else { return nil }
                return try await send(owed)
            }
            if let receipts { return receipts }
        }
        return []
    }

    private static let maxMetricSwitches = 4

    private enum Owed {
        /// A fan-out row for this destination.
        case delivery(PendingDelivery)
        /// An unmigrated global batch with no fan-out rows.
        case batch(PendingBatch)

        var batch: PendingBatch {
            switch self {
            case .delivery(let delivery): delivery.batch
            case .batch(let batch): batch
            }
        }
    }

    private func nextOwed() async throws -> Owed? {
        let owed = try await store.transact {
            try $0.pendingDeliveries(
                destinationID: DestinationID(rawValue: destinationName),
                limit: 1
            )
        }
        if let delivery = owed.first { return .delivery(delivery) }
        let batches = try await store.transact { tx in
            try tx.pendingBatches().filter { batch in
                try !tx.hasDeliveryObligations(batchID: batch.id)
            }
        }
        return batches.first.map(Owed.batch)
    }

    private func send(_ owed: Owed) async throws -> [DeliveryReceipt] {
        switch owed {
        case .delivery(let delivery):
            try await sendAttempt(
                batch: delivery.batch,
                expectedRecords: delivery.expectedRecords,
                grant: scope ?? delivery.scopeSnapshot,
                project: true
            )
        case .batch(let batch):
            try await sendAttempt(
                batch: batch,
                expectedRecords: batch.expectedRecords,
                grant: scope,
                project: false
            )
        }
    }

    private func sendAttempt(
        batch: PendingBatch,
        expectedRecords: Int,
        grant: DestinationExportScope?,
        project: Bool
    ) async throws -> [DeliveryReceipt] {
        if expectedRecords == 0 {
            let receipt = DeliveryReceipt(
                batchID: batch.id,
                accepted: 0,
                statusOnly: false
            )
            let settlement = try await store.transact { tx in
                try FanoutObligation.settle(
                    receipt: receipt,
                    destinationID: destinationName,
                    on: tx
                )
            }
            FanoutObligation.unlink(settlement)
            return [receipt]
        }
        var attempt = batch
        var skipRangeGate = false
        if project {
            let scratch = URL(fileURLWithPath: batch.payloadURL).deletingLastPathComponent()
            let url = try FanoutPayload.attemptURL(
                canonical: batch,
                destinationID: destinationName,
                expectedRecords: expectedRecords,
                scope: grant,
                scratchDirectory: scratch
            )
            attempt.payloadURL = url.path
            skipRangeGate = url.path != batch.payloadURL
        }
        attempt.expectedRecords = expectedRecords
        defer {
            if attempt.payloadURL != batch.payloadURL {
                try? FileManager.default.removeItem(atPath: attempt.payloadURL)
            }
        }
        #if DEBUG
        let receipt = try await DeliveryExecutor.send(
            batch: attempt,
            destination: destination,
            destinationName: destinationName,
            store: store,
            faults: faults,
            clock: clock,
            scope: grant,
            skipRangeGate: skipRangeGate,
            trigger: trigger
        )
        #else
        let receipt = try await DeliveryExecutor.send(
            batch: attempt,
            destination: destination,
            destinationName: destinationName,
            store: store,
            clock: clock,
            scope: grant,
            skipRangeGate: skipRangeGate,
            trigger: trigger
        )
        #endif
        #if DEBUG
        try faults.hit(.afterAckBeforeRelease)
        #endif
        let settlement = try await store.transact { tx in
            try FanoutObligation.settle(
                receipt: receipt,
                destinationID: destinationName,
                on: tx
            )
        }
        FanoutObligation.unlink(settlement)
        return [receipt]
    }
}
