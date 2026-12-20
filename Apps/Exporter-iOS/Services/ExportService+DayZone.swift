// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import AppServices
import CorrectnessEngine
import Foundation

extension ExportService {
    /// The zone daily totals are counted in (#223), pinned now if no export has yet.
    func dailyTotalsZone() async throws -> String {
        let store = try stateStore(try AppFiles.applicationSupportRoot())
        return try await DayZone.context(store: store).timeZoneIdentifier
    }

    /// #241: moves daily totals to the phone's current zone after a move, without a
    /// wipe. The engine forgets its day-labelled state; the backfill checkpoints, which
    /// hold day labels too, go with it, and every destination is owed its history
    /// again so its totals are rebuilt in the new days.
    func useCurrentZoneForDailyTotals() async throws {
        let root = try AppFiles.applicationSupportRoot()
        let store = try stateStore(root)
        // The checkpoint files go while the re-pin still holds every gate, so a backfill
        // already running cannot write its old-zone checkpoint back after them.
        let changed = try await DayZone.repin(store: store, atEpoch: Date().timeIntervalSince1970) {
            for mode in [BackfillMode.raw, .aggregateOnly] {
                let checkpoint = root.appendingPathComponent(Self.backfillCheckpointName(mode))
                try removeIfPresent(checkpoint)
                try removeIfPresent(ArchiveCompletionManifest.url(adjacentToCheckpoint: checkpoint))
            }
        }
        guard changed else { return }
        try await AppDestinations.repository.recordFullBackfillOwed()
        reloadStatusWidget()
    }
}
