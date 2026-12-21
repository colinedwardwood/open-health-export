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
    public static func limitedHistoryNotice(_ earliestDays: [MetricID: String]) -> StatusNotice? {
        guard let from = earliestDays.values.max() else { return nil }
        let what: LocalizedCopy.Argument
        if earliestDays.count == 1, let metric = earliestDays.keys.first {
            what = .text(MetricCatalog.declaration(for: metric)?.displayName ?? metric.rawValue)
        } else {
            what = .copy(LocalizedCopy("%lld types", .number(earliestDays.count), singular: "1 type"))
        }
        return StatusNotice(
            id: "limited-health-history",
            title: "Health shares only recent history",
            detail: LocalizedCopy(
                "Apple Health lets %@ read %@ only from %@ onward, so nothing earlier is exported. To share all of it, open the Health app, tap your profile, then Apps, then %@.",
                .text(ProductName.display),
                what,
                .text(from),
                .text(ProductName.display)
            ),
            tone: .attention
        )
    }
}
