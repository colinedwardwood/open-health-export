// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain

extension ErrorClass {
    /// The class an error carries, or nil for one nothing here classifies. A keychain
    /// the lock keeps sealed is the lock, a deferral the next unlocked wake retries,
    /// not a fault (#62, #278). The engine's read path, launch-failure recording and
    /// the status copy all classify through this one rule.
    public static func classifying(_ error: Error) -> ErrorClass? {
        if let secret = error as? SecretStoreError, secret == .locked { return .deviceLocked }
        if let send = error as? DestinationSendError { return send.errorClass }
        return nil
    }
}
