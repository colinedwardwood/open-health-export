// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import AppServices
import EnginePorts
import Testing

@Test func manualExportIsFreeForEveryState() {
    for state in [UnlockState.sourceBuild, .locked, .unlocked, .revoked] {
        #expect(AutomationGate.allows(.manual, state: state))
        #expect(AutomationGate.allows(.widgetControl, state: state))
    }
}

@Test func automaticRunsNeedTheUnlock() {
    let automatic: [RunTrigger] = [.observerQuery, .bgAppRefresh, .bgProcessing, .shortcut, .appForeground, .launch]
    for trigger in automatic {
        #expect(!AutomationGate.allows(trigger, state: .locked), "\(trigger)")
        #expect(!AutomationGate.allows(trigger, state: .revoked), "\(trigger)")
        #expect(AutomationGate.allows(trigger, state: .unlocked), "\(trigger)")
        #expect(AutomationGate.allows(trigger, state: .sourceBuild), "\(trigger)")
    }
    // Every trigger is classified, so a new one can't slip through ungated.
    #expect(RunTrigger.allCases.count == automatic.count + 2)
}

/// #298: onboarding names what's free and what the unlock adds, with the App Store's
/// price when StoreKit has it, and says nothing where there is nothing to buy.
@Test func onboardingSaysWhatIsFreeOnlyWhereThereIsSomethingToBuy() {
    #expect(UnlockDecision.freeTierCopy(.sourceBuild, price: "$14.99") == nil)
    #expect(UnlockDecision.freeTierCopy(.unlocked, price: "$14.99") == nil)
    let priced = UnlockDecision.freeTierCopy(.locked, price: "£14.99")?.english
    #expect(priced == "Free: Export now and the Control Centre button. A one-time unlock for £14.99 adds automatic exports and Shortcuts.")
    let unpriced = UnlockDecision.freeTierCopy(.revoked, price: nil)?.english
    #expect(unpriced == "Free: Export now and the Control Centre button. A one-time unlock adds automatic exports and Shortcuts.")
}

/// The free-tier sentence names Export now and the Control Centre button by hand. If a
/// trigger changes tier, this fails so the sentence is rewritten with it.
@Test func theFreeTierSentenceNamesExactlyTheManualTriggers() {
    let named: Set<RunTrigger> = [.manual, .widgetControl]
    #expect(Set(RunTrigger.allCases.filter(AutomationGate.isManual)) == named)
}

/// #311: the "how it runs" line beside the free-tier sentence names Shortcuts only
/// where a Shortcut can run, so onboarding never offers them free and sells them too.
@Test func onboardingNamesShortcutsOnlyWhereTheyRun() {
    for state in [UnlockState.sourceBuild, .unlocked, .locked, .revoked] {
        let line = UnlockDecision.whenItRunsCopy(state).english
        #expect(line.contains("Shortcut") == AutomationGate.allows(.shortcut, state: state))
        #expect(line.contains("Shortcut") == (UnlockDecision.freeTierCopy(state, price: nil) == nil))
        // Background exports are automatic, so without the unlock they are named as its.
        #expect(line.hasPrefix("With the unlock") == !state.isUnlocked)
    }
}

@Test func aRevokedUnlockKeepsEverythingAndSaysSo() {
    #expect(UnlockDecision.summary(.revoked).english.contains("unchanged"))
    #expect(!UnlockState.revoked.isUnlocked)
}

// #210: the store build's unlock cache and its reading of StoreKit, which a dev-signed
// soak never exercises.

/// Nothing saved (a reinstall, a new device, a first launch) or anything unreadable starts
/// locked; a saved source-build answer never unlocks a store build; the store's own
/// answers round-trip, since a background wake decides with them.
@Test(arguments: [
    (nil, UnlockState.locked), ("", .locked), ("garbage", .locked), ("sourceBuild", .locked),
    ("locked", .locked), ("unlocked", .unlocked), ("revoked", .revoked),
] as [(String?, UnlockState)])
func theStoreBuildCacheStartsLockedUnlessItSavedAnAnswer(raw: String?, expected: UnlockState) {
    #expect(UnlockDecision.cached(raw) == expected)
}

@Test func aPurchaseOrAFamilySharingGrantUnlocks() {
    // StoreKit lists a family member's shared purchase among current entitlements, the
    // same as the person's own.
    #expect(UnlockDecision.storeState(currentRevoked: [false], latestRevoked: nil) == .unlocked)
    // Bought it and also shared by family; one revoked does not take the other away.
    #expect(UnlockDecision.storeState(currentRevoked: [true, false], latestRevoked: nil) == .unlocked)
}

@Test func aRefundOrAStoppedFamilyShareIsRevoked() {
    #expect(UnlockDecision.storeState(currentRevoked: [true], latestRevoked: nil) == .revoked)
    // Refunded entitlements can drop out of the current list; the latest transaction says so.
    #expect(UnlockDecision.storeState(currentRevoked: [], latestRevoked: true) == .revoked)
}

@Test func neverBoughtIsLocked() {
    #expect(UnlockDecision.storeState(currentRevoked: [], latestRevoked: nil) == .locked)
    #expect(UnlockDecision.storeState(currentRevoked: [], latestRevoked: false) == .locked)
}

/// A refresh that started before a newer one doesn't get to save its answer.
@Test func onlyTheNewestUnlockRefreshSavesItsAnswer() {
    var refreshes = UnlockRefreshSequence()
    let launch = refreshes.begin()
    let purchase = refreshes.begin()
    #expect(refreshes.isNewest(purchase))
    #expect(!refreshes.isNewest(launch))
    let update = refreshes.begin()
    #expect(!refreshes.isNewest(purchase))
    #expect(refreshes.isNewest(update))
}

/// #210: the unlock can land before, during or after launch's check; the foreground
/// export runs once whichever way they interleave.
@Test func anUnlockAfterALockedLaunchCheckRunsTheExportOnce() {
    var launch = LaunchAutomation()
    let r1 = launch.checkAtLaunch(allowed: false)
    #expect(!r1)
    let r2 = launch.unlockArrived(allowed: true)
    #expect(r2)
    let r3 = launch.unlockArrived(allowed: true)
    #expect(!r3)
}

@Test func anUnlockBeforeTheLaunchCheckLeavesItToTheCheck() {
    var launch = LaunchAutomation()
    let r4 = launch.unlockArrived(allowed: true)
    #expect(!r4)
    let r5 = launch.checkAtLaunch(allowed: true)
    #expect(r5)
    let r6 = launch.unlockArrived(allowed: true)
    #expect(!r6)
}

/// After a reinstall the unlock can arrive before the disclosure and destination are set
/// up again: the export waits for setup instead of being spent.
@Test func anUnlockBeforeSetupLeavesTheExportToSetupFinishing() {
    var launch = LaunchAutomation()
    let a = launch.checkAtLaunch(allowed: false)
    #expect(!a)
    let b = launch.unlockArrived(allowed: false)
    #expect(!b)
    let c = launch.setupFinished(allowed: true)
    #expect(c)
    let d = launch.setupFinished(allowed: true)
    #expect(!d)
    let e = launch.unlockArrived(allowed: true)
    #expect(!e)
}

@Test func anUnlockBeforeTheLaunchCheckStillLetsSetupRunTheExport() {
    var launch = LaunchAutomation()
    let a = launch.unlockArrived(allowed: false)
    #expect(!a)
    let b = launch.checkAtLaunch(allowed: false)
    #expect(!b)
    let c = launch.setupFinished(allowed: true)
    #expect(c)
}

/// A first install never sees an unlock arrive; its first export stays onboarding's.
@Test func setupWithoutAnUnlockArrivingRunsNothing() {
    var launch = LaunchAutomation()
    let a = launch.checkAtLaunch(allowed: false)
    #expect(!a)
    let b = launch.setupFinished(allowed: true)
    #expect(!b)
}

@Test func anUnlockAfterALaunchThatExportedRunsNothingMore() {
    var launch = LaunchAutomation()
    let r7 = launch.checkAtLaunch(allowed: true)
    #expect(r7)
    let r8 = launch.unlockArrived(allowed: true)
    #expect(!r8)
}
