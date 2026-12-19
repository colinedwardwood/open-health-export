// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain
import Observation

/// The only authentication seam used by the optional foreground privacy gate.
/// Export and destination-delivery code deliberately have no dependency on it.
@MainActor
public protocol UserPresenceAuthenticating {
    func authenticate(reason: String) async -> Bool
}

/// The optional app lock. Locked whenever the app leaves the foreground; unlocked only by
/// a prompt that was answered while the app stayed in front.
@MainActor
@Observable
public final class AppPrivacyGate {
    public enum State: Equatable {
        case locked
        case authenticating
        case unlocked
    }

    public private(set) var state: State = .locked
    public private(set) var authenticationFailed = false

    @ObservationIgnored
    private let authenticator: any UserPresenceAuthenticating
    /// The prompt on screen, so a second caller waits for its answer instead of
    /// being refused while it is up.
    @ObservationIgnored
    private var prompt: Task<Bool, Never>?
    /// Bumped whenever the gate is reset or relocked, so an answer to a prompt shown
    /// before that cannot unlock the app afterwards (SEC-11).
    @ObservationIgnored
    private var generation = 0

    public init(authenticator: any UserPresenceAuthenticating) {
        self.authenticator = authenticator
    }

    public func prepare(enabled: Bool) {
        invalidatePrompt()
        state = enabled ? .locked : .unlocked
        authenticationFailed = false
    }

    public func lockIfEnabled(_ enabled: Bool) {
        guard enabled else { return }
        invalidatePrompt()
        state = .locked
        authenticationFailed = false
    }

    @discardableResult
    public func authenticateIfNeeded(enabled: Bool) async -> Bool {
        guard enabled else {
            state = .unlocked
            authenticationFailed = false
            return true
        }
        guard state != .unlocked else { return true }
        if let prompt {
            let waited = generation
            return await prompt.value && generation == waited
        }

        let started = generation
        state = .authenticating
        let prompt = Task { [authenticator] in
            await authenticator.authenticate(reason: "Unlock \(ProductName.display)")
        }
        self.prompt = prompt
        let authenticated = await prompt.value
        guard generation == started else { return false }
        self.prompt = nil
        state = authenticated ? .unlocked : .locked
        authenticationFailed = !authenticated
        return authenticated
    }

    private func invalidatePrompt() {
        generation += 1
        prompt = nil
    }
}
