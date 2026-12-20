// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain
import Testing
import Watchdog

@Test func combinedExportIsPartialWhenAnySelectedTypeReturnedNothing() {
    let mixed: [RunOutcome.Kind] = Array(repeating: .success, count: 29)
        + Array(repeating: .successNothingDue, count: 12)
    #expect(CombinedExportSummary.kind(mixed) == .partial)
    #expect(CombinedExportSummary.typesWithData(mixed) == 29)
    #expect(
        CombinedExportSummary.copy(mixed)
            == "Partial · 29 of 41 types returned data. Review coverage."
    )
    #expect(
        CombinedExportSummary.kind(Array(repeating: .success, count: 41)) == .success
    )
    #expect(
        CombinedExportSummary.copy(Array(repeating: .successNothingDue, count: 41))
            == "Nothing new to export."
    )
    #expect(!CombinedExportSummary.copy(mixed).lowercased().contains("success: 0"))
    #expect(CombinedExportSummary.progress(current: 24, total: 41) == "Reading 24 of 41 types")
}

@Test func combinedExportCopyParksMeteredAndLowPowerAsDeferred() {
    #expect(CombinedExportSummary.copy([.blockedUnmetered]) == "Export deferred.")
    #expect(CombinedExportSummary.kind([.success, .blockedUnmetered]) == .blockedUnmetered)
}

@Test func ux38ShortcutKindBranchesOnSuccessPartialAndFailureClasses() {
    #expect(CombinedExportSummary.shortcutKind([.success, .success]) == "success")
    #expect(
        CombinedExportSummary.shortcutKind([.success, .successNothingDue]) == "partial"
    )
    #expect(CombinedExportSummary.shortcutKind([.failed]) == "failed")
    #expect(CombinedExportSummary.shortcutKind([.localNetworkDenied]) == "blocked")
    #expect(CombinedExportSummary.shortcutKind([.blockedUnmetered]) == "deferred")
    #expect(CombinedExportSummary.shortcutKind([.blockedLowPower]) == "deferred")
    #expect(CombinedExportSummary.shortcutKind([.blockedDeviceLocked]) == "deferred")
    #expect(CombinedExportSummary.shortcutKind([.unknownAck]) == "sentUnconfirmed")
    #expect(
        CombinedExportSummary.shortcutKind([.success, .unknownAck]) == "sentUnconfirmed"
    )
    #expect(
        CombinedExportSummary.shortcutKind(Array(repeating: .successNothingDue, count: 3))
            == "nothingDue"
    )
    #expect(CombinedExportSummary.shortcutKind([.failed, .unknownAck]) == "failed")
    #expect(CombinedExportSummary.shortcutKind([.localNetworkDenied, .failed]) == "failed")
}

@Test func combinedPartialOverwritesLastPerTypeOutcomeOnSnapshot() {
    var snapshot = DestinationStatusSnapshot(
        destinationID: "local-file",
        enabled: true,
        lastOutcome: "successNothingDue",
        writtenAtEpoch: 1
    )
    snapshot.applyLastOutcome(
        CombinedExportSummary.kind([.success, .successNothingDue]).rawValue
    )
    #expect(snapshot.lastOutcome == "partial")
    #expect(snapshot.state == .partial)
}

/// #218: one destination held back by the lock while another delivered is not a
/// locked device for the Shortcut, though each type's combined outcome reads locked.
@Test func aShortcutReportsALockedDeviceOnlyWhenEveryDestinationWasLocked() {
    #expect(CombinedExportSummary.kind([.blockedDeviceLocked, .success]) == .blockedDeviceLocked)
    #expect(!CombinedExportSummary.everyDestinationLocked(attempted: [
        "local-file": [.success, .success],
        "mqtt": [.blockedDeviceLocked, .blockedDeviceLocked],
    ]))
    #expect(CombinedExportSummary.everyDestinationLocked(attempted: [
        "local-file": [.blockedDeviceLocked],
        "mqtt": [.blockedDeviceLocked],
    ]))
    #expect(!CombinedExportSummary.everyDestinationLocked(attempted: [:]))
    #expect(!CombinedExportSummary.everyDestinationLocked(attempted: ["mqtt": []]))
}

/// Disjoint scopes and queue-only delivery: a destination with no outcome of its own
/// for a type has no entry, so it neither makes the run locked nor hides the lock.
@Test func aDestinationThatWasNotAttemptedSaysNothingAboutTheLock() {
    // mqtt covers only this type and was locked; local-file had no type in common.
    #expect(CombinedExportSummary.everyDestinationLocked(attempted: [
        "mqtt": [.blockedDeviceLocked],
    ]))
    // The companion only queued; local-file delivered.
    #expect(!CombinedExportSummary.everyDestinationLocked(attempted: [
        "local-file": [.success],
    ]))
}

/// Destinations that could not be rebuilt count by why: the lock, or anything else.
@Test func unreconstructedDestinationsCountAsLockedOnlyForTheLock() {
    #expect(CombinedExportSummary.everyDestinationLocked(
        attempted: [:],
        unreconstructed: ["https": .deviceLocked, "mqtt": .deviceLocked]
    ))
    #expect(!CombinedExportSummary.everyDestinationLocked(
        attempted: [:],
        unreconstructed: ["https": .deviceLocked, "mqtt": .internalFault]
    ))
    #expect(CombinedExportSummary.everyDestinationLocked(
        attempted: ["local-file": [.blockedDeviceLocked]],
        unreconstructed: ["https": .deviceLocked]
    ))
    #expect(!CombinedExportSummary.everyDestinationLocked(
        attempted: ["local-file": [.success]],
        unreconstructed: ["https": .deviceLocked]
    ))
}

/// A one-destination run has no per-destination rows: its combined outcome is that
/// destination's own, so a lone locked destination still reads as locked.
@Test func aLoneDestinationAnswersWithTheCombinedOutcome() {
    #expect(CombinedExportSummary.attemptedKind(own: nil, combined: .blockedDeviceLocked, destinations: 1) == .blockedDeviceLocked)
    #expect(CombinedExportSummary.attemptedKind(own: nil, combined: .blockedDeviceLocked, destinations: 2) == nil)
    #expect(CombinedExportSummary.attemptedKind(own: .success, combined: .blockedDeviceLocked, destinations: 2) == .success)
    let lone = ["mqtt": [CombinedExportSummary.attemptedKind(own: nil, combined: .blockedDeviceLocked, destinations: 1)!]]
    #expect(CombinedExportSummary.everyDestinationLocked(attempted: lone))
}
