// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain
import DiagnosticBundle
import Foundation
import NetEgress
import RunJournal

/// The Settings > Diagnostics content: what the screen lists and what the share sheet
/// hands over are the same lines. Every line is built from allowlisted fields only. The
/// run list comes from the redacted bundle, launch failures show a stage and a known
/// error class, and network activity shows kinds and counts with the host withheld.
public struct DiagnosticsReport: Sendable, Equatable {
    public var buildLines: [String]
    public var exportLines: [String]
    public var launchLines: [String]
    /// #208: observer exports that ran past HealthKit's acknowledgement budget.
    public var wakeLines: [String]
    /// #120: each destination's sends and losses over the last seven days.
    public var deliveryLines: [String]
    public var networkLines: [String]

    public static let title = "KeepMyMetrics diagnostics"
    public static let noneLine = "None recorded."
    /// "Last exports" is the newest few, not the whole history.
    public static let maxExportLines = 10

    /// The plain text the share sheet carries.
    public var text: String {
        let sections = [
            ("Build", buildLines),
            ("Last exports", exportLines),
            ("Launch failures", launchLines),
            ("Background wakes", wakeLines),
            ("Delivery, last 7 days", deliveryLines),
            ("Network activity (hosts withheld)", networkLines),
        ]
        return ([Self.title] + sections.map { title, lines in
            "\n\(title)\n" + lines.joined(separator: "\n")
        }).joined(separator: "\n") + "\n"
    }

    /// `bundlePayload` is the redacted bundle from `BundleAssembler`.
    public static func make(
        bundlePayload: Data,
        launchIssues: [LaunchIssue],
        network: [NetworkActivityRow],
        wakeBudgetOverruns: [WakeRecord] = [],
        deliveries: [DeliveryAccount] = []
    ) -> DiagnosticsReport {
        let document = (try? JSONSerialization.jsonObject(with: bundlePayload)) as? [String: Any] ?? [:]
        let header = document["header"] as? [String: Any] ?? [:]
        let runs = document["runs"] as? [[String: Any]] ?? []
        let buildKeys = [
            ("App version", "appVersion"), ("Source commit", "sourceCommit"),
            ("Build hash", "buildHash"), ("OS", "osVersion"), ("Device", "deviceModel"),
            ("Generated", "generatedAt"),
        ]
        var buildLines = buildKeys.compactMap { label, key in
            (header[key] as? String).flatMap { $0.isEmpty ? nil : "\(label): \($0)" }
        }
        if let degraded = header["degraded"] as? [String], !degraded.isEmpty {
            buildLines.append("Degraded: " + degraded.joined(separator: ", "))
        }
        let runKeys = ["outcome", "trigger", "errorClass", "samplesRead", "samplesCommitted", "samplesAcked"]
        let exportLines = runs.reversed().prefix(Self.maxExportLines).map { run in
            runKeys.compactMap { key in run[key].map { "\(key)=\($0)" } }.joined(separator: " ")
        }
        let launchLines = launchIssues.sorted { $0.atEpoch > $1.atEpoch }.map { issue in
            // Only a known class is echoed; anything else could be free text.
            let errorClass = ErrorClass(rawValue: issue.errorClass)?.rawValue ?? "unknown"
            let when = Date(timeIntervalSince1970: issue.atEpoch).ISO8601Format()
            let code = issue.errorCode.map { " code=" + ErrorCode.sanitized($0) } ?? ""
            return "\(issue.stage.rawValue) errorClass=\(errorClass)\(code) at \(when)"
        }
        let wakeLines: [String] = wakeBudgetOverruns.map(\.atEpoch).max().map { last in
            let when = Date(timeIntervalSince1970: last).ISO8601Format()
            return ["observer_wake_budget exceeded=\(wakeBudgetOverruns.count) last at \(when)"]
        } ?? []
        let networkLines = network.enumerated().map { index, row in
            "destination \(index + 1): \(row.kinds.sorted().joined(separator: ",")) · \(row.count) attempts · \(row.bytes) bytes"
        }
        return DiagnosticsReport(
            buildLines: buildLines,
            exportLines: exportLines.isEmpty ? [noneLine] : exportLines,
            launchLines: launchLines.isEmpty ? [noneLine] : launchLines,
            wakeLines: wakeLines.isEmpty ? [noneLine] : wakeLines,
            deliveryLines: deliveries.isEmpty ? [noneLine] : deliveries.map(\.line),
            networkLines: networkLines.isEmpty ? [noneLine] : networkLines
        )
    }
}

extension TransparencyService {
    public func diagnosticsReport(
        environment: DiagnosticEnvironment,
        launchIssues: [LaunchIssue],
        wakeBudgetOverruns: [WakeRecord],
        destinations: [String]
    ) async throws -> DiagnosticsReport {
        attachNetworkActivityLedger()
        return DiagnosticsReport.make(
            bundlePayload: try diagnosticBundle(environment: environment).payload,
            launchIssues: launchIssues,
            network: EgressAttemptLog.persistentSnapshot(),
            wakeBudgetOverruns: wakeBudgetOverruns,
            deliveries: try await deliveryAccounts(destinations: destinations)
        )
    }
}
