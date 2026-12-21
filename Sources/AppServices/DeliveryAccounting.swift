// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CorrectnessEngine
import EnginePorts
import Foundation

/// #120: what each destination was sent and lost over the last seven days, counted
/// from the egress ledger so the numbers reconcile with its rows. A delivery writes
/// `<attempt>:attempt` and then one outcome row; a batch dropped from the queue writes
/// one row for every destination still owed it.
public struct DeliveryAccount: Sendable, Equatable {
    public var destinationID: String
    /// Delivery attempts started.
    public var sent = 0
    public var acknowledged = 0
    /// Answered without confirming every record, so the batch is sent again.
    public var unconfirmed = 0
    /// Refused, errored, or accepted only in part. The batch stays queued for a retry.
    public var failed = 0
    public var evictedBatches = 0
    public var evictedRecords = 0
    public var expiredBatches = 0
    public var expiredRecords = 0

    public init(destinationID: String) {
        self.destinationID = destinationID
    }

    var isEmpty: Bool {
        sent + acknowledged + unconfirmed + failed + evictedBatches + expiredBatches == 0
    }

    public var line: String {
        "\(destinationID): sent \(sent) · acknowledged \(acknowledged) · unconfirmed \(unconfirmed)"
            + " · failed \(failed) · evicted \(evictedBatches) (\(evictedRecords) records)"
            + " · expired \(expiredBatches) (\(expiredRecords) records)"
    }
}

public enum DeliveryAccounting {
    public static let window: TimeInterval = 7 * 24 * 60 * 60

    /// One account per destination in `destinations` with a row in the window, in that
    /// order. Rows naming any other destination are left out. An expiry row for a
    /// batch with no per-destination obligations names every enabled destination
    /// (`ExportPlan.owedDestinationLabel`) and counts for each of them.
    public static func accounts(
        ledger: [EgressEntry],
        destinations: [String],
        nowEpoch: TimeInterval
    ) -> [DeliveryAccount] {
        var accounts = Dictionary(uniqueKeysWithValues: destinations.map { ($0, DeliveryAccount(destinationID: $0)) })
        for entry in ledger where entry.wallTimeEpoch > nowEpoch - window {
            for id in ExportPlan.owedDestinationIDs(fromLabel: entry.destination) {
                accounts[id]?.count(entry)
            }
        }
        return destinations.compactMap { accounts[$0] }.filter { !$0.isEmpty }
    }
}

private extension DeliveryAccount {
    mutating func count(_ entry: EgressEntry) {
        switch entry.outcomeKind {
        case QueueAdmission.evictedOutcome:
            evictedBatches += 1
            evictedRecords += entry.sampleCount
        case QueueExpiry.expiredOutcome:
            expiredBatches += 1
            expiredRecords += entry.sampleCount
        default:
            switch DeliveryPhase(outcomeKind: entry.outcomeKind) {
            case .attempt: sent += 1
            case .acknowledged: acknowledged += 1
            case .unknownAck: unconfirmed += 1
            case .failed, .partial: failed += 1
            case nil: break
            }
        }
    }
}
