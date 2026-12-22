// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain
import EnginePorts
import Foundation

/// UX-26: a killed export cannot write its own outcome. Next launch seals every
/// leftover `open_runs` row as `cancelledBySystem` with the partial extent it had.
public enum InterruptedRunRecovery {
    /// Only runs opened before `openedBeforeEpoch`, the current process's start, are
    /// leftovers. A run this process opened is still going: recovery can run after an
    /// export has started, and sealing it would report a live run as cancelled.
    public static func seal(
        store: any StateStore,
        nowEpoch: TimeInterval,
        openedBeforeEpoch: TimeInterval
    ) async throws -> [OpenRun] {
        try await store.transact { tx in
            let open = try tx.loadOpenRuns().filter { $0.startedAtEpoch < openedBeforeEpoch }
            for run in open {
                let durationMillis = max(0, Int(((nowEpoch - run.startedAtEpoch) * 1000).rounded()))
                try tx.appendJournal(
                    RunEvent(
                        runID: RunID(rawValue: "run-\(run.metric.rawValue)"),
                        outcomeKind: RunOutcome.Kind.cancelledBySystem.rawValue,
                        detail: "os_termination",
                        trigger: run.trigger,
                        samplesRead: run.samplesRead,
                        samplesCommitted: run.samplesCommitted,
                        samplesAcked: run.samplesAcked,
                        wallTimeEpoch: nowEpoch,
                        errorClass: ErrorClass.cancelledBySystem.rawValue,
                        facts: RunHistoryFacts(
                            destinationID: run.destinationID,
                            metric: run.metric.rawValue,
                            durationMillis: durationMillis,
                            redactedPayload: RunHistoryDetail.redactedPayload(
                                metric: run.metric.rawValue,
                                records: run.samplesCommitted,
                                byteCount: 0,
                                windowStartDay: nil,
                                windowEndDay: nil
                            )
                        )
                    )
                )
                try tx.closeOpenRun(destinationID: run.destinationID, metric: run.metric)
            }
            return open
        }
    }
}
