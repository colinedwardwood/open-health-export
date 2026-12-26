// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain
import EnginePorts
import MetricCatalog

extension StatusNotices {
    /// #254: on iOS 27 someone can let Health share only the past 30 days. Then
    /// backfill, "Send earlier history" and reconcile reach no further back, while
    /// everything looks complete, so Status says how far reads go and how to share more.
    /// `earliestDays` holds only the types Health limits, with the first readable day.
    /// Types are grouped by that day, so each one is named with its own day; a group
    /// of more than `namedPerDay` types is counted instead of listed.
    public static func limitedHistoryNotice(_ earliestDays: [MetricID: String]) -> StatusNotice? {
        let byDay = Dictionary(grouping: earliestDays, by: \.value)
        let groups = byDay.keys.sorted().map { day -> LocalizedCopy in
            let names = byDay[day, default: []]
                .map {
                    MetricCatalog.declaration(for: $0.key)?.displayName
                        ?? supplementalNames[$0.key.rawValue] ?? $0.key.rawValue
                }
                .sorted()
            let what: LocalizedCopy.Argument = names.count > namedPerDay
                ? .copy(LocalizedCopy("%lld types", .number(names.count), singular: "1 type"))
                : .text(names.joined(separator: ", "))
            return LocalizedCopy("%@ from %@", what, .text(day))
        }
        guard let first = groups.first else { return nil }
        let list = groups.dropFirst().reduce(first) { LocalizedCopy("%@; %@", .copy($0), .copy($1)) }
        return StatusNotice(
            id: "limited-health-history",
            title: "Health shares only recent history",
            detail: LocalizedCopy(
                "Apple Health lets %@ read only recent history: %@. Nothing earlier is exported. To share all of it, open the Health app, tap your profile, then Apps, then %@.",
                .text(ProductName.display),
                .copy(list),
                .text(ProductName.display)
            ),
            tone: .attention
        )
    }

    static let namedPerDay = 3

    /// Records the export reads alongside a catalogue type, with no declaration of
    /// their own: the pairing of a systolic and a diastolic reading.
    static let supplementalNames = ["blood_pressure": "Blood pressure pairings"]
}
