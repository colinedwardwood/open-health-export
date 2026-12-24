// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import NetEgress
import UIKit

/// Holds a background-task assertion for the length of one HTTP exchange, so an export
/// that is mid-upload when the app leaves the foreground can usually finish. iOS may
/// still end the assertion early; the Idempotency-Key and the anchored re-send cover a
/// request cut off there (#27).
struct BackgroundTaskHTTPTransport: HTTPTransport {
    let inner: any HTTPTransport

    func execute(_ request: OutboundHTTPRequest) async throws -> OutboundHTTPResponse {
        let assertion = await BackgroundAssertion(name: SettingsStore.exportBackgroundTaskName)
        do {
            let response = try await inner.execute(request)
            await assertion.end()
            return response
        } catch {
            await assertion.end()
            throw error
        }
    }

    func identityProbe() async throws -> TLSIdentity? {
        try await inner.identityProbe()
    }

    func applyingPin(_ pin: PinRecord) -> any HTTPTransport {
        BackgroundTaskHTTPTransport(inner: inner.applyingPin(pin))
    }
}

/// A background-task assertion, ended by the caller or when iOS's time runs out.
/// Also held around the observer export loop (#208).
@MainActor
final class BackgroundAssertion {
    private var identifier = UIBackgroundTaskIdentifier.invalid

    init(name: String) {
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}

/// #208: background time for one observer wake, begun on HealthKit's callback thread
/// before the delivery is acknowledged, and ended once its export task has run.
///
/// Unchecked Sendable: `identifier` is only touched under `lock`.
final class ObserverWakeHold: @unchecked Sendable {
    private let lock = NSLock()
    private var identifier = UIBackgroundTaskIdentifier.invalid

    /// The `HealthKitObserverCoordinator.WorkHold` the app passes.
    static func begin() -> @Sendable () -> Void {
        let hold = ObserverWakeHold()
        let start = {
            MainActor.assumeIsolated {
                let id = UIApplication.shared.beginBackgroundTask(
                    withName: SettingsStore.observerExportBackgroundTaskName
                ) { hold.end() }
                hold.lock.withLock { hold.identifier = id }
            }
        }
        // Synchronous, so the time is held before the callback can acknowledge.
        if Thread.isMainThread { start() } else { DispatchQueue.main.sync(execute: start) }
        return { hold.end() }
    }

    private func end() {
        let id = lock.withLock {
            let id = identifier
            identifier = .invalid
            return id
        }
        guard id != .invalid else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated { UIApplication.shared.endBackgroundTask(id) }
        }
    }
}
