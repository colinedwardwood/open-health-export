// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain
import CoreTemporal
import DestinationTrust
import EnginePorts
import Foundation

/// One transport attempt with a durable begin/outcome pair (R-30). There is deliberately no
/// retry loop here; the scheduler may invoke it once again in a later wake.
enum DeliveryExecutor {
    static func send(
        batch: PendingBatch,
        destination: VerifiedDestination,
        destinationName: String,
        store: any StateStore,
        clock: any Clock = SystemClock(),
        scope: DestinationExportScope? = nil,
        skipRangeGate: Bool = false,
        trigger: RunTrigger = .manual
    ) async throws -> DeliveryReceipt {
        try await sendImpl(
            batch: batch,
            destination: destination,
            destinationName: destinationName,
            store: store,
            clock: clock,
            scope: scope,
            skipRangeGate: skipRangeGate,
            trigger: trigger,
            beforeAckObservation: {}
        )
    }

    #if DEBUG
    static func send(
        batch: PendingBatch,
        destination: VerifiedDestination,
        destinationName: String,
        store: any StateStore,
        faults: any ExportFaultInjector,
        clock: any Clock = SystemClock(),
        scope: DestinationExportScope? = nil,
        skipRangeGate: Bool = false,
        trigger: RunTrigger = .manual
    ) async throws -> DeliveryReceipt {
        try await sendImpl(
            batch: batch,
            destination: destination,
            destinationName: destinationName,
            store: store,
            clock: clock,
            scope: scope,
            skipRangeGate: skipRangeGate,
            trigger: trigger,
            beforeAckObservation: { try faults.hit(.afterDestinationWriteBeforeAck) }
        )
    }
    #endif

    /// A queued batch's labels are read in the zone that wrote them. A zone this host
    /// cannot resolve is a refusal, never a guess (#223).
    private static func rangeContext(
        of batch: PendingBatch,
        scope: DestinationExportScope
    ) throws -> TemporalContext {
        guard let context = batch.rangeContext else {
            throw ExportScopeViolation.rangeDayMalformed(
                destinationID: scope.destinationID,
                metric: batch.metric,
                boundary: .rangeStart,
                value: batch.rangeTimeZone ?? ""
            )
        }
        return context
    }

    private static func sendImpl(
        batch: PendingBatch,
        destination: VerifiedDestination,
        destinationName: String,
        store: any StateStore,
        clock: any Clock,
        scope: DestinationExportScope?,
        skipRangeGate: Bool,
        trigger: RunTrigger,
        beforeAckObservation: () throws -> Void
    ) async throws -> DeliveryReceipt {
        if let scope, !batch.metric.rawValue.isEmpty {
            try ExportScopeGate.require(metric: batch.metric, scope: scope)
            if !skipRangeGate {
                try ExportScopeGate.require(
                    metric: batch.metric,
                    rangeStartDay: batch.rangeStartDay,
                    rangeEndDay: batch.rangeEndDay,
                    scope: scope,
                    context: try rangeContext(of: batch, scope: scope)
                )
            }
        }
        let attemptID = UUID().uuidString.lowercased()
        try await append(
            phase: .attempt,
            attemptID: attemptID,
            batch: batch,
            destinationName: destinationName,
            store: store,
            atEpoch: clock.now().timeIntervalSince1970
        )
        do {
            let receipt = try await destination.sink.send(
                fileHandle: batch.payloadURL,
                idempotencyKey: batch.id
            )
            if receipt.traceparentAutoDisabled {
                await journalNotice(
                    RunEvent.traceparentAutoDisabledOutcomeKind, detail: "retried_without_header",
                    batch: batch, receipt: receipt, destinationName: destinationName,
                    trigger: trigger, store: store, clock: clock
                )
            }
            if !receipt.sidecarsWritten {
                await journalNotice(
                    RunEvent.sidecarsNotWrittenOutcomeKind,
                    detail: receipt.csvWritten ? RunEvent.sidecarsCSVWrittenDetail : "",
                    batch: batch, receipt: receipt, destinationName: destinationName,
                    trigger: trigger, store: store, clock: clock
                )
            }
            try beforeAckObservation()
            let phase: DeliveryPhase
            let result: DeliveryAttemptResult
            if receipt.unconfirmed > 0 {
                phase = .unknownAck
                result = .unknownAck
            } else if receipt.accepted < batch.expectedRecords {
                phase = .partial
                result = .failed(.transientServer)
            } else {
                phase = .acknowledged
                result = .acknowledged
            }
            try await append(
                phase: phase,
                attemptID: attemptID,
                batch: batch,
                destinationName: destinationName,
                store: store,
                atEpoch: clock.now().timeIntervalSince1970
            )
            try await recordBreaker(result, destinationName: destinationName, store: store, clock: clock)
            return receipt
        } catch {
            try await append(
                phase: .failed,
                attemptID: attemptID,
                batch: batch,
                destinationName: destinationName,
                store: store,
                atEpoch: clock.now().timeIntervalSince1970
            )
            try await recordBreaker(
                .failed(retryClass(from: error)),
                destinationName: destinationName,
                store: store,
                clock: clock
            )
            throw error
        }
    }

    private static func retryClass(from error: Error) -> RetryClass {
        guard let send = error as? DestinationSendError else {
            return .transientNetwork
        }
        switch send {
        case .destinationUnreachable:
            return .transientNetwork
        case .localNetworkDenied:
            return .auth
        case .cancelledBySystem, .budgetExhausted, .deviceLocked, .lowPowerMode:
            return .storeLocked
        case .awaitingUnmetered:
            return .awaitingUnmetered
        case .healthDataRestricted:
            return .auth
        case .internalFault:
            return .protocol
        }
    }

    private static func recordBreaker(
        _ result: DeliveryAttemptResult,
        destinationName: String,
        store: any StateStore,
        clock: any Clock
    ) async throws {
        let now = clock.now()
        try await store.transact { tx in
            let current = RetryPolicy.age(
                snapshot: try DestinationBreaker.load(from: tx, destinationID: destinationName),
                now: now
            )
            let next = RetryPolicy.record(result, snapshot: current, now: now, jitter: 1)
            try DestinationBreaker.save(next, to: tx, destinationID: destinationName)
        }
    }

    /// A note beside a delivered batch for History (#302). Best effort: the batch was
    /// delivered, so a journal hiccup here must not turn it into a failure.
    private static func journalNotice(
        _ outcomeKind: String,
        detail: String,
        batch: PendingBatch,
        receipt: DeliveryReceipt,
        destinationName: String,
        trigger: RunTrigger,
        store: any StateStore,
        clock: any Clock
    ) async {
        try? await store.transact { tx in
            try tx.appendJournal(
                RunEvent(
                    runID: RunID(rawValue: batch.id.rawValue),
                    outcomeKind: outcomeKind,
                    detail: detail,
                    trigger: trigger,
                    samplesCommitted: receipt.accepted,
                    wallTimeEpoch: clock.now().timeIntervalSince1970,
                    facts: RunHistoryFacts(
                        destinationID: destinationName,
                        metric: batch.metric.rawValue,
                        byteCount: attemptedBytes(batch)
                    )
                )
            )
        }
    }

    /// The size of the file this attempt sent. Fan-out can project a narrower payload
    /// than the canonical batch without updating `byteCount`, so read it from disk.
    private static func attemptedBytes(_ batch: PendingBatch) -> Int {
        let size = try? FileManager.default.attributesOfItem(atPath: batch.payloadURL)[.size] as? NSNumber
        return size?.intValue ?? batch.byteCount
    }

    private static func append(
        phase: DeliveryPhase,
        attemptID: String,
        batch: PendingBatch,
        destinationName: String,
        store: any StateStore,
        atEpoch: TimeInterval
    ) async throws {
        try await store.transact {
            try $0.appendLedger(
                EgressEntry(
                    destination: destinationName,
                    sampleCount: batch.expectedRecords,
                    outcomeKind: phase.outcomeKind(attemptID: attemptID),
                    byteCount: batch.byteCount,
                    wallTimeEpoch: atEpoch
                )
            )
        }
    }
}

/// The ledger row a delivery attempt writes, as `<attempt UUID>:<phase>`: one
/// `attempt` row when it starts and one outcome row when it ends (#120 counts them).
public enum DeliveryPhase: String, Sendable {
    case attempt
    case acknowledged
    case unknownAck = "unknown_ack"
    case partial
    case failed

    func outcomeKind(attemptID: String) -> String { "\(attemptID):\(rawValue)" }

    /// The phase of a delivery row; nil for any other row, such as `run:failed`.
    public init?(outcomeKind: String) {
        let parts = outcomeKind.split(separator: ":")
        guard parts.count == 2, UUID(uuidString: String(parts[0])) != nil else { return nil }
        self.init(rawValue: String(parts[1]))
    }
}
