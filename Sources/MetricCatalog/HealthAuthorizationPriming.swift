// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain
/// UX-03 / UX-04: the HealthKit pre-alert screen. One in-content button, titled
/// Continue, naming the types about to be requested and that Apple does not
/// report which types were turned off.
public enum HealthAuthorizationPriming {
    public static var title: LocalizedCopy {
        LocalizedCopy("Next, %@ will ask for permission", .text(DeviceNoun.current))
    }
    public static let continueTitle: LocalizedCopy = "Continue"
    public static let sheetFollows: LocalizedCopy =
        "Apple's permission sheet is next. Turn on whatever you're comfortable with. You can change it any time in Health."
    /// iOS 27 adds a page to the sheet that limits reads to the past 30 days (#254).
    /// Taking it would make backfill and "Send earlier history" stop at 30 days.
    public static let historyChoice: LocalizedCopy =
        "If Apple asks how much data to share, choose All Recorded Data and Future Data to export your earlier history. Past 30 Days and Future Data gives this app only the last 30 days."
    public static var invisibility: LocalizedCopy {
        LocalizedCopy(
            "One thing worth knowing: %@ does not tell apps what you turned off. If a type is switched off, it looks to us exactly like a type you have no data for.",
            .text(DeviceNoun.current)
        )
    }

    public static func typeCountCopy(_ count: Int) -> LocalizedCopy {
        LocalizedCopy(
            "We're about to ask for read access to %lld types of health data you selected.",
            .number(count),
            singular: "We're about to ask for read access to 1 type of health data you selected."
        )
    }
}
