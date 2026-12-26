// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain
import EnginePorts
import Foundation

/// Whether this install has the one-time unlock (D-08a, D-08b, #68).
public enum UnlockState: String, Sendable, Equatable, Codable {
    /// Built from source: everything is unlocked, always (D-08a).
    case sourceBuild
    /// App Store build without the purchase: manual export to every destination.
    case locked
    /// Purchased, or shared through Family Sharing.
    case unlocked
    /// Refunded or revoked. Behaves as locked; nothing configured is deleted.
    case revoked

    public var isUnlocked: Bool {
        self == .sourceBuild || self == .unlocked
    }
}

/// D-08b: the free tier is everything the person starts themselves; the unlock adds
/// everything that runs on its own. Security notices and updates are never gated,
/// and neither is any destination, data type or setting.
public enum AutomationGate {
    /// Runs the person starts by hand. Shortcuts are not among them: a Shortcut can
    /// be scheduled as an automation, which is the automatic export the unlock adds.
    public static func isManual(_ trigger: RunTrigger) -> Bool {
        switch trigger {
        case .manual, .widgetControl:
            true
        case .observerQuery, .bgAppRefresh, .bgProcessing, .shortcut, .appForeground, .launch:
            false
        }
    }

    public static func allows(_ trigger: RunTrigger, state: UnlockState) -> Bool {
        isManual(trigger) || state.isUnlocked
    }
}

/// The current state. A store build decides it from StoreKit in the foreground, and saves
/// the answer so background wakes, which can't wait on the App Store, still decide offline.
public enum UnlockDecision {
    /// #210: a store build's state from StoreKit. `currentRevoked` holds, for each of the
    /// unlock's current entitlements, whether StoreKit revoked it (a refund, or Family
    /// Sharing stopped). A Family Sharing grant is listed there like the person's own
    /// purchase, so neither is filtered out. `latestRevoked` is asked only when there are
    /// no current entitlements, to tell a refund from never having bought it.
    public static func storeState(currentRevoked: [Bool], latestRevoked: Bool?) -> UnlockState {
        if currentRevoked.contains(false) { return .unlocked }
        return currentRevoked.contains(true) || latestRevoked == true ? .revoked : .locked
    }

    /// #210: what a store build assumes before StoreKit answers, from the last answer it
    /// saved. A reinstall, a new device or a first launch has none, and starts locked
    /// until the first refresh in the foreground; manual export works meanwhile.
    /// `sourceBuild` is never a store build's answer, so a stray one doesn't unlock.
    public static func cached(_ raw: String?) -> UnlockState {
        switch raw.flatMap(UnlockState.init(rawValue:)) {
        case .unlocked: .unlocked
        case .revoked: .revoked
        case .locked, .sourceBuild, nil: .locked
        }
    }

    /// #298: what onboarding says, before setup, about what's free and what the unlock
    /// adds, so nobody learns it from Status afterwards. Nil when there is nothing to buy.
    public static func freeTierCopy(_ state: UnlockState, price: String?) -> LocalizedCopy? {
        guard !state.isUnlocked else { return nil }
        guard let price else {
            return "Free: Export now and the Control Centre button. A one-time unlock adds automatic exports and Shortcuts."
        }
        return LocalizedCopy(
            "Free: Export now and the Control Centre button. A one-time unlock for %@ adds automatic exports and Shortcuts.",
            .text(price)
        )
    }

    /// #311: how onboarding says exports start. Shortcuts are named only where they
    /// run (`AutomationGate.isManual` leaves them to the unlock), so this never
    /// contradicts `freeTierCopy` beside it.
    public static func whenItRunsCopy(_ state: UnlockState) -> LocalizedCopy {
        if state.isUnlocked {
            return "Background exports happen when iOS allows. Export now, the Control Centre button or a Shortcut runs one when you choose."
        }
        return "With the unlock, background exports happen when iOS allows. Export now or the Control Centre button runs one when you choose."
    }

    /// What Status and Settings say about it.
    public static func summary(_ state: UnlockState) -> LocalizedCopy {
        switch state {
        case .sourceBuild:
            "Built from source: automatic exports are included."
        case .unlocked:
            "Unlocked. Exports run on their own as iOS allows."
        case .locked:
            "Export now works with every destination. The one-time unlock adds automatic exports."
        case .revoked:
            "The unlock was refunded or revoked, so exports run only when you tap Export now. Your destinations and settings are unchanged."
        }
    }
}

/// #210: unlock refreshes overlap (launch, `Transaction.updates`, purchase, restore) and
/// each suspends while StoreKit answers, so an older one can finish last. Only the newest
/// refresh may save its answer, or a stale `locked` could overwrite a purchase.
public struct UnlockRefreshSequence: Sendable {
    private var newest = 0

    public init() {}

    /// Called as a refresh starts; the ticket names it.
    public mutating func begin() -> Int {
        newest += 1
        return newest
    }

    /// Whether the refresh holding `ticket` is still the newest one started.
    public func isNewest(_ ticket: Int) -> Bool {
        ticket == newest
    }
}

/// #210: one launch's automatic foreground export, decided by the launch check, by the
/// unlock when that arrives after the check (a reinstall has nothing saved), or, when the
/// unlock arrived but the app wasn't set up yet (a reinstall also loses the disclosure and
/// the destination), by setup finishing. At most once: the unlock can land while launch is
/// suspended, before or after its check.
public struct LaunchAutomation: Sendable {
    private var launchChecked = false
    private var unlockSeen = false
    private var exported = false

    public init() {}

    /// The launch check. `allowed` is whether automatic export may run now; returns it.
    public mutating func checkAtLaunch(allowed: Bool) -> Bool {
        launchChecked = true
        exported = allowed
        return allowed
    }

    /// The unlock arrived. True when the foreground export should run now: launch has
    /// checked and ran nothing, and `allowed` says the app is set up for automatic export.
    /// Before the check, launch sees the unlock itself.
    public mutating func unlockArrived(allowed: Bool) -> Bool {
        unlockSeen = true
        return take(allowed)
    }

    /// Setup finished. True when the unlock arrived this launch but launch ran nothing,
    /// and `allowed` now says the app is set up. A first install, which never sees an
    /// unlock arrive, leaves its first export to onboarding as before.
    public mutating func setupFinished(allowed: Bool) -> Bool {
        guard unlockSeen else { return false }
        return take(allowed)
    }

    private mutating func take(_ allowed: Bool) -> Bool {
        guard launchChecked, !exported, allowed else { return false }
        exported = true
        return true
    }
}
