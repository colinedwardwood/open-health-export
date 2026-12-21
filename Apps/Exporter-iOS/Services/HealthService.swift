// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import AppServices
import CoreDomain
import CoreTemporal
import CorrectnessEngine
import EnginePorts
import Foundation
import HealthKitSource
import RunJournal
import StorageSQLite
import WidgetKit

/// The observer-registration failures in the app's preferences (key in SettingsStore).
struct PreferencesObserverFailureStorage: ObserverFailureStorage {
    private var key: String { SettingKey.observerRegistrationFailures.rawValue }

    func load() -> [String: String]? {
        UserDefaults.standard.dictionary(forKey: key) as? [String: String]
    }

    func save(_ failures: [String: String]?) {
        if let failures {
            UserDefaults.standard.set(failures, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
}

/// Health authorization, revocation and observers (#42). The decisions live in
/// `HealthObserverPolicy` / `HealthAuthorizationPlan` (AppServices, tested); this is the
/// HealthKit, file and notification side.
struct HealthService: Sendable {
    let root: @Sendable () throws -> URL
    let store: @Sendable (URL) throws -> SQLiteStateStore
    let selectedMetrics: @Sendable () async throws -> [MetricID]
    let owedDestinations: @Sendable () -> [String]
    let failureLog: ObserverFailureLog

    func wakeLedger() throws -> WakeLedger {
        WakeLedger(path: try root().appendingPathComponent("wake-ledger.log").path)
    }

    /// #208: observer wakes whose export outlasted the acknowledgement budget.
    func wakeBudgetOverruns() throws -> WakeLedger {
        WakeLedger(path: try root().appendingPathComponent("wake-budget-overruns.log").path)
    }

    /// R-44: checks the tracked grant for a revocation and, if one happened, drops what
    /// was owed, stops background delivery and tells the user. True when revoked.
    @discardableResult
    func observeAuthorizationChanges() async throws -> Bool {
        let root = try root()
        let metrics = try await selectedMetrics()
        guard !metrics.isEmpty else { return false }
        let grant = HealthAuthorizationGrant(
            id: HealthAuthorizationPlan.grantID,
            metrics: metrics
        )
        let observer = HealthAuthorizationObserver(
            recordURL: root.appendingPathComponent("health-authorization.json")
        )
        let changes = try await observer.observe(
            grants: [grant],
            atEpoch: Date().timeIntervalSince1970
        )
        guard !changes.isEmpty else { return false }

        let store = try store(root)
        let owed = owedDestinations()
        for change in changes {
            for purge in HealthAuthorizationPlan.purges(
                grantID: change.grant.id,
                metrics: change.grant.metrics,
                observedAtEpoch: change.observedAtEpoch,
                owedDestinations: owed
            ) {
                try await store.purgeType(
                    metric: purge.metric,
                    reason: purge.reason,
                    destination: purge.destination,
                    atEpoch: purge.atEpoch
                )
            }
            await HealthKitBackgroundDelivery.disable(metrics: change.grant.metrics)
            _ = try await LocalUserNotifier().notify(
                UserNotice(
                    kind: .healthAccessRevoked,
                    destination: change.grant.id
                )
            )
        }
        WidgetCenter.shared.reloadTimelines(ofKind: "ExportStatusWidget")
        return true
    }

    /// After the user asks Health for access again, every selected type exports again.
    func reenableAfterAuthorizationRequest() async throws {
        let store = try store(try root())
        for metric in try await selectedMetrics() {
            try await store.reenableType(
                metric: metric,
                reason: HealthAuthorizationPlan.reenableReason
            )
        }
    }

    /// #254: the selected types Health limits to recent history, each with the first
    /// day the app may read. Empty when nothing is limited or Health can't say.
    func limitedHistoryDays() async -> [MetricID: String] {
        #if DEBUG
        if let seeded = UITestFixtures.limitedHistoryDays { return seeded }
        #endif
        guard let metrics = try? await selectedMetrics(), !metrics.isEmpty else { return [:] }
        // The day is only shown, so the phone's zone does; pinning the export zone
        // (DayZone.context) would write to the store on every check.
        let context = TemporalContext(recordedZone: TemporalContext.currentZoneIdentifier) ?? .utc
        return (try? await HealthKitAuthorization.earliestAuthorizedDays(for: metrics, context: context)) ?? [:]
    }

    /// Asks Health for one destination's types, once its scope is configured.
    func requestReadAccess(for scope: DestinationExportScope) async throws {
        guard let metrics = HealthAuthorizationPlan.readRequest(
            for: scope,
            disclosureAcknowledged: UserDefaults.standard.bool(
                forKey: SettingKey.disclosureAcknowledged.rawValue
            )
        ) else { return }
        try await HealthKitAuthorization.requestReadAccess(metrics: metrics)
    }

    /// Registers one observer per selected type. Each wake first checks for a
    /// revocation, then hands the type to `onWake`. Failures are recorded (#28).
    func startObservers(
        onWake: @escaping @Sendable (MetricID) async -> Void
    ) async throws -> HealthKitObserverCoordinator {
        let coordinator = HealthKitObserverCoordinator(
            wakeLedger: try wakeLedger(),
            overrunLedger: try wakeBudgetOverruns(),
            holdForWork: ObserverWakeHold.begin
        )
        let metrics = try await selectedMetrics()
        guard !metrics.isEmpty else {
            failureLog.record([:])
            return coordinator
        }
        let registration = try await coordinator.start(
            metrics: metrics
        ) { metric in
            _ = try? await observeAuthorizationChanges()
            await onWake(metric)
        }
        failureLog.record(registration.failures)
        return coordinator
    }

    func observerRegistrationFailureSummary() -> String? {
        failureLog.summary()
    }
}

enum AppHealth {
    static let service = HealthService(
        root: { try AppFiles.applicationSupportRoot() },
        store: { root in
            try StateStoreHost.store(path: root.appendingPathComponent("state.sqlite").path)
        },
        selectedMetrics: { try await AppDestinations.repository.selectedMetrics() },
        owedDestinations: {
            DestinationRepository.healthDestinationIDs.filter { AppDestinations.repository.isEnabled($0) }
        },
        failureLog: ObserverFailureLog(storage: PreferencesObserverFailureStorage())
    )
}
