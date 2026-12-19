// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import AppServices
import LocalAuthentication

struct LocalAuthenticationAdapter: UserPresenceAuthenticating {
    func authenticate(reason: String) async -> Bool {
        let context = LAContext()
        context.localizedCancelTitle = "Keep locked"

        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            return false
        }

        do {
            return try await context.evaluatePolicy(
                .deviceOwnerAuthentication,
                localizedReason: reason
            )
        } catch {
            return false
        }
    }
}

/// SEC-65: the app has no stored-credential reveal feature. Authentication does
/// not turn a saved token or password into displayable text; credentials can
/// only be replaced through secure entry controls.
enum CredentialPresentationPolicy {
    static let allowsStoredCredentialReveal = false
    static let copy =
        "Saved credential values are never shown. Replace a credential by entering a new one."
}

#if DEBUG
/// Deterministic adapter used only by UI tests. Production builds always use
/// LocalAuthenticationAdapter.
@MainActor
final class TestUserPresenceAuthenticator: UserPresenceAuthenticating {
    private var outcomes: [Bool]

    init(outcomes: [Bool]) {
        self.outcomes = outcomes
    }

    func authenticate(reason _: String) async -> Bool {
        outcomes.isEmpty ? false : outcomes.removeFirst()
    }
}

@MainActor
enum UserPresenceAuthenticatorFactory {
    static func make() -> any UserPresenceAuthenticating {
        switch ProcessInfo.processInfo.environment["OHE_TEST_USER_PRESENCE"] {
        case "allow":
            TestUserPresenceAuthenticator(outcomes: [true])
        case "deny":
            TestUserPresenceAuthenticator(outcomes: [false, false])
        case "allow-then-deny":
            TestUserPresenceAuthenticator(outcomes: [true, false, false])
        default:
            LocalAuthenticationAdapter()
        }
    }
}
#else
@MainActor
enum UserPresenceAuthenticatorFactory {
    static func make() -> any UserPresenceAuthenticating {
        LocalAuthenticationAdapter()
    }
}
#endif
