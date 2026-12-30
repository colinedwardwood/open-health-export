// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import EnginePorts
import Foundation
import Testing
import Watchdog

@Test func ux36TenFailuresInAnHourProduceOneNotification() {
    var state = NotificationRateLimitState()
    let results = (0 ..< 10).map { attempt in
        NotificationRateLimit.claim(
            kind: .exportFailed,
            destinationID: "destination-a",
            nowEpoch: TimeInterval(attempt * 6 * 60),
            state: &state
        )
    }
    #expect(results.filter { $0 }.count == 1)
}

@Test func ux36FailureLimitIsPerDestinationAndReopensAfterTwentyFourHours() {
    var state = NotificationRateLimitState()
    #expect(
        NotificationRateLimit.claim(
            kind: .exportFailed,
            destinationID: "destination-a",
            nowEpoch: 0,
            state: &state
        )
    )
    #expect(
        NotificationRateLimit.claim(
            kind: .exportFailed,
            destinationID: "destination-b",
            nowEpoch: 60,
            state: &state
        )
    )
    #expect(
        !NotificationRateLimit.claim(
            kind: .exportFailed,
            destinationID: "destination-a",
            nowEpoch: 23 * 60 * 60,
            state: &state
        )
    )
    #expect(
        NotificationRateLimit.claim(
            kind: .exportFailed,
            destinationID: "destination-a",
            nowEpoch: 24 * 60 * 60,
            state: &state
        )
    )
}

@Test func ux36OverdueAndFailedShareOneDestinationBucketWhileTrustBypassesIt() {
    var state = NotificationRateLimitState()
    #expect(
        NotificationRateLimit.claim(
            kind: .exportOverdue,
            destinationID: "destination-a",
            nowEpoch: 100,
            state: &state
        )
    )
    #expect(
        !NotificationRateLimit.claim(
            kind: .exportFailed,
            destinationID: "destination-a",
            nowEpoch: 200,
            state: &state
        )
    )
    #expect(
        NotificationRateLimit.claim(
            kind: .destinationTrustLost,
            destinationID: "destination-a",
            nowEpoch: 201,
            state: &state
        )
    )
}

@Test func ux36PlatformNotifierPersistsCooldownAndThreadsByDestination() throws {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let notifier = try String(
        contentsOf: root.appendingPathComponent(
            "Apps/Exporter-iOS/LocalUserNotifier.swift"
        ),
        encoding: .utf8
    )
    #expect(notifier.contains("SettingKey.notificationCooldownV1"))
    #expect(notifier.contains(#""dest.\(notice.destinationID)""#))
    #expect(notifier.contains(#""failure.\(notice.destinationID)""#))
    #expect(notifier.contains("FailureNotificationPayload.userInfo(for:"))
    let payload = try String(
        contentsOf: root.appendingPathComponent(
            "Sources/Watchdog/UserFacingErrorRoute.swift"
        ),
        encoding: .utf8
    )
    #expect(payload.contains(#"notificationPolicyVersionKey = "notification_policy_version""#))
    #expect(payload.contains("notificationPolicyVersionKey: 1"))

    // #42: the setup paths' status writes moved to DestinationSetupService.
    let harness = try [
        "Apps/Exporter-iOS/Services/ExportService.swift",
        "Apps/Exporter-iOS/Services/ExportService+Automatic.swift",
        "Apps/Exporter-iOS/Services/ExportService+Backfill.swift",
        "Apps/Exporter-iOS/Services/ExportService+Destinations.swift",
        "Apps/Exporter-iOS/Services/ExportService+Lifecycle.swift",
    ].map { try String(contentsOf: root.appendingPathComponent($0), encoding: .utf8) }.joined() + String(
        contentsOf: root.appendingPathComponent(
            "Sources/AppServices/DestinationSetupService.swift"
        ),
        encoding: .utf8
    )
    for destinationID in ["local-file", "https", "mqtt", "companion"] {
        #expect(
            harness.contains("destinationID: \"\(destinationID)\"")
                || harness.contains("destinationID: String = \"\(destinationID)\""),
            "\(destinationID) failure path is not wired"
        )
    }
}

@Test func ux35NotificationAuthorizationIsProvisionalUntilARealFailure() throws {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let notifier = try String(
        contentsOf: root.appendingPathComponent(
            "Apps/Exporter-iOS/LocalUserNotifier.swift"
        ),
        encoding: .utf8
    )
    // Every notice asks only for provisional delivery; the full request lives in
    // requestAlerts(), which a person triggers from a failure they are looking at.
    #expect(notifier.contains("options: [.alert, .sound, .badge, .provisional]"))
    #expect(notifier.components(separatedBy: "options: [.alert, .sound, .badge]\n").count == 2)
    #expect(notifier.contains("func requestAlerts()"))
    let overdue = try #require(notifier.range(of: "func rescheduleExportOverdue("))
    let overdueBody = notifier[overdue.upperBound...].prefix(1_500)
    #expect(overdueBody.contains("Self.quietAuthorization(center)"))
    #expect(!notifier.contains("settings.authorizationStatus == .authorized"))

    let lifecycle = try String(
        contentsOf: root.appendingPathComponent(
            "Apps/Exporter-iOS/AppLifecycleCoordinator.swift"
        ),
        encoding: .utf8
    )
    #expect(!lifecycle.contains("requestAuthorization"))
    #expect(!lifecycle.contains("LocalUserNotifier"))
    // The tap handler runs and finishes on the main thread: an `async` or nonisolated
    // form called UIKit's completion handler off it, and UIKit aborted the app.
    #expect(lifecycle.contains("@preconcurrency UNUserNotificationCenterDelegate"))
    #expect(lifecycle.contains("withCompletionHandler completionHandler: @escaping () -> Void"))
    #expect(!lifecycle.contains("nonisolated func userNotificationCenter"))
    #expect(lifecycle.contains("fromOpenURLString"))
}
