// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain
import CoreTemporal
import EnginePorts
import Foundation
import MetricCatalog

/// #223: daily totals are local days in one zone per state store, pinned at its first
/// export. Census, emitted index, dirty days, queued batches and backfill checkpoints
/// all store bare `yyyy-MM-dd` labels, so reading them in whatever zone the phone is in
/// now would shift every one of them after travel. Travel therefore does not move the
/// day boundary; wiping the state store clears the pin, and `repin` moves it (#241).
/// A store that exported before the pin existed pins UTC, the zone its labels were
/// written in.
public enum DayZone {
    /// The pinned zone's context, pinning `current` if nothing is pinned yet. A pinned
    /// zone this host cannot resolve falls back to UTC, the zone labels used before.
    public static func context(
        store: any StateStore,
        current: String = TemporalContext.currentZoneIdentifier
    ) async throws -> TemporalContext {
        let pinned = try await store.transact { try $0.pinDayZone(current) }
        return TemporalContext(recordedZone: pinned) ?? .utcHost
    }

    /// #241: whether `context` is still the zone this store's day labels are in. A run
    /// builds its context before it waits for its gate, so one queued behind a re-pin
    /// would otherwise write old-zone labels the store has just forgotten. Such a run
    /// ends as nothing due, and the next one reads in the new zone.
    static func ifPinned(
        _ temporal: TemporalContext,
        in store: any StateStore,
        run body: () async throws -> RunOutcome
    ) async throws -> RunOutcome {
        let zone = temporal.timeZoneIdentifier
        guard try await context(store: store, current: zone).timeZoneIdentifier == zone else {
            // Nothing was due in a zone that is no longer pinned.
            return RunOutcome.derive(from: RunTally(nothingDue: true))
        }
        return try await body()
    }

    /// #241: moves daily totals to `zone` after a permanent move, without a wipe.
    ///
    /// Every metric's run gate is held, so no run that read in the old zone can commit
    /// old-zone day labels afterwards. The store then forgets its day-labelled state
    /// and the cursors that lead back to it, so the next run reads as a first export
    /// does: raw samples go out again under their own UUIDs, which receivers upsert,
    /// and new daily totals carry the new `tzId` and so a new `bucketKey`. Totals sent
    /// before keep their old zone (wire spec, "Time zone change mid-window"); nothing
    /// is tombstoned, because the emitted index that tombstones come from is empty.
    /// Returns false, changing nothing, when `zone` is already pinned.
    /// `alsoClearing` runs while every gate is held, for state kept outside the store
    /// that must change with the pin: backfill checkpoint files, and the record that
    /// every destination is owed its history again. It runs before the store changes,
    /// and the store change is the last step: if anything fails, the old zone is still
    /// pinned and a retry does all of it again.
    @discardableResult
    public static func repin(
        store: any StateStore,
        to zone: String = TemporalContext.currentZoneIdentifier,
        metrics: Set<MetricID> = Set(MetricCatalog.selectable.map(\.id)),
        atEpoch: TimeInterval,
        alsoClearing: @Sendable () async throws -> Void = {}
    ) async throws -> Bool {
        guard TemporalContext(recordedZone: zone) != nil else {
            throw DayZoneError.unknownZone
        }
        return try await MetricRunGate.shared.holdingAll(metrics.union([checkpointGate])) {
            // `pinDayZone` only writes when nothing is pinned yet, and then it pins UTC
            // if day labels exist (the zone they were written in) or `zone` if none do,
            // when there is nothing to clear. Either way the pin still matches the labels
            // if a step below fails.
            guard try await store.transact({ try $0.pinDayZone(zone) }) != zone else { return false }
            try await alsoClearing()
            try await store.transact { tx in
                try tx.repinDayZone(zone)
                try tx.appendLedger(
                    EgressEntry(
                        destination: "local-device",
                        sampleCount: 0,
                        outcomeKind: "day_zone_repinned",
                        wallTimeEpoch: atEpoch
                    )
                )
            }
            return true
        }
    }

    /// The gate a backfill checkpoint write takes. A checkpoint is written between
    /// sweeps, holding no metric's gate, so `repin` holds this one as well.
    static let checkpointGate = MetricID(rawValue: "ohe.day-zone.checkpoint")

    /// #241: runs `body`, a write of day labels kept outside any run, only while `zone`
    /// is still pinned. A backfill that started before a re-pin stops here rather than
    /// writing its old-zone checkpoint back after the re-pin cleared it.
    public static func whilePinned<T: Sendable>(
        _ zone: String,
        in store: any StateStore,
        _ body: () async throws -> T
    ) async throws -> T {
        try await MetricRunGate.shared.holding(checkpointGate) {
            guard try await context(store: store, current: zone).timeZoneIdentifier == zone else {
                throw DayZoneError.movedSinceStart
            }
            return try await body()
        }
    }
}

public enum DayZoneError: Error, Equatable {
    /// This host's time zone database has no zone by that identifier.
    case unknownZone
    /// Daily totals moved to another zone while this work was under way.
    case movedSinceStart
}

/// #241: the Settings copy for moving daily totals to the phone's current zone. Zone
/// names arrive already localised by the caller.
public enum DayZoneCopy {
    public static let header: LocalizedCopy = "Daily totals"
    public static func pinned(_ zoneName: String) -> LocalizedCopy {
        LocalizedCopy("Daily totals use days in %@.", .text(zoneName))
    }
    public static func action(_ zoneName: String) -> LocalizedCopy {
        LocalizedCopy("Use %@ instead", .text(zoneName))
    }
    public static let footer: LocalizedCopy =
        "Totals already sent keep their old time zone. Your Health history is sent again so its daily totals use the new days."
    public static func confirmTitle(_ zoneName: String) -> LocalizedCopy {
        LocalizedCopy("Use %@ for daily totals?", .text(zoneName))
    }
    public static let confirmMessage: LocalizedCopy =
        "This can take as long as your first export. Nothing your destinations already received is deleted."
}
