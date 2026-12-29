// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain
import Foundation

/// #52: what About must show. The licence and where the source is (ADR-0005), the
/// privacy policy App Review looks for (5.1.1(i)), terms and support.
public enum About {
    public static let repository = "https://github.com/colinedwardwood/open-health-export"

    public static let copyright: LocalizedCopy = "© 2026 Colin Edward Wood and contributors"
    public static let licence: LocalizedCopy =
        "Source-available under the Functional Source License 1.1 (FSL-1.1-ALv2). Each version becomes Apache-2.0 two years after release. The KeepMyMetrics name and app icon aren't covered (TRADEMARKS.md)."
    public static let warranty: LocalizedCopy =
        "It comes with no warranty, to the extent permitted by law. See the licence for details."
    public static let medical: LocalizedCopy = "This is not a medical device. It does not diagnose or treat anything."

    public struct Link: Sendable, Equatable, Identifiable {
        public var title: LocalizedCopy
        public var url: URL
        public var id: String { title.key }
    }

    /// Linked at their source in the repository until the project's own site exists;
    /// a paid app uses Apple's standard licence agreement as its terms.
    public static let privacyPolicy = Link(
        title: "Privacy policy",
        url: URL(string: "\(repository)/blob/main/PRIVACY.md")!
    )

    public static let links: [Link] = [
        privacyPolicy,
        Link(title: "Terms of use", url: URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!),
        Link(title: "Support", url: URL(string: "\(repository)/blob/main/SUPPORT.md")!),
        Link(title: "Report a security problem", url: URL(string: "\(repository)/blob/main/SECURITY.md")!),
        Link(title: "Licence", url: URL(string: "\(repository)/blob/main/LICENSE")!),
    ]

    /// The source this build was made from: the commit when known, otherwise the
    /// repository.
    public static func sourceLink(commit: String) -> URL {
        BuildIdentity.sourceLink(commit: commit).flatMap(URL.init(string:)) ?? URL(string: repository)!
    }

    public static func versionLine(version: String, build: String, commit: String) -> LocalizedCopy {
        let short: LocalizedCopy.Argument = commit.count >= 7 && commit != "unspecified"
            ? .text(String(commit.prefix(7)))
            : .copy("unknown commit")
        return LocalizedCopy("Version %@ (%@) · %@", .text(version), .text(build), short)
    }
}
