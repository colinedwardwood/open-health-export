// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreTemporal
import EnginePorts
import Foundation

/// #223: daily totals are local days in one zone per state store, pinned at its first
/// export. Census, emitted index, dirty days, queued batches and backfill checkpoints
/// all store bare `yyyy-MM-dd` labels, so reading them in whatever zone the phone is in
/// now would shift every one of them after travel. Travel therefore does not move the
/// day boundary; wiping the state store clears the pin. A store that exported before
/// the pin existed pins UTC, the zone its labels were written in.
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
}
