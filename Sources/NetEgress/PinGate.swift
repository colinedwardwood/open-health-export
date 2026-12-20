// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import Foundation

/// SEC-5 (#114): only the leaf key is pinned. An `issuer` policy used to compare the
/// chain's second certificate without checking that it signed the leaf, so any chain
/// that carried the right intermediate passed; it was removed rather than kept unsafe.
public enum PinPolicy: String, Sendable, Equatable {
    case leaf
}

public struct PinRecord: Sendable, Equatable {
    public var leafSPKISha256: String
    public var issuerSPKISha256: String
    public var firstSeen: String
    public var policy: PinPolicy

    public init(leafSPKISha256: String, issuerSPKISha256: String, firstSeen: String, policy: PinPolicy) {
        self.leafSPKISha256 = leafSPKISha256
        self.issuerSPKISha256 = issuerSPKISha256
        self.firstSeen = firstSeen
        self.policy = policy
    }
}

public enum PinOutcome: Sendable, Equatable {
    case firstUse(PinRecord)
    case matched
    case mismatch
    case noTLS
}

public enum PinError: Error, Equatable, LocalizedError {
    case mismatch
    case notPinned

    public var errorDescription: String? {
        switch self {
        case .mismatch:
            "The destination identity changed. Export stopped before sending data."
        case .notPinned:
            "The destination is not pinned yet."
        }
    }
}

public enum PinGate {
    public static func evaluate(
        observed: TLSIdentity?,
        stored: PinRecord?,
        policy: PinPolicy,
        observedAt: String
    ) -> PinOutcome {
        guard let observed else { return .noTLS }
        // An empty digest is a missing key, never a match: two empty strings are equal.
        guard !observed.leafSPKISha256.isEmpty else { return .mismatch }
        guard let stored else {
            return .firstUse(
                PinRecord(
                    leafSPKISha256: observed.leafSPKISha256,
                    issuerSPKISha256: observed.issuerSPKISha256,
                    firstSeen: observedAt,
                    policy: policy
                )
            )
        }
        guard !stored.leafSPKISha256.isEmpty else { return .mismatch }
        return observed.leafSPKISha256 == stored.leafSPKISha256 ? .matched : .mismatch
    }

    public static func requireMatch(observed: TLSIdentity?, stored: PinRecord) throws {
        switch evaluate(observed: observed, stored: stored, policy: stored.policy, observedAt: stored.firstSeen) {
        case .matched:
            return
        case .noTLS:
            return
        case .firstUse:
            throw PinError.notPinned
        case .mismatch:
            throw PinError.mismatch
        }
    }
}
