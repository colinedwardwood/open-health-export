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

@Test func sourceBuildsAreAlwaysUnlocked() {
    #expect(UnlockDecision.state(isStoreBuild: false, hasEntitlement: false, wasRevoked: true, lastKnown: .locked) == .sourceBuild)
}

@Test func storeBuildsFollowStoreKitAndRememberTheLastAnswerOffline() {
    #expect(UnlockDecision.state(isStoreBuild: true, hasEntitlement: true, wasRevoked: false, lastKnown: nil) == .unlocked)
    #expect(UnlockDecision.state(isStoreBuild: true, hasEntitlement: false, wasRevoked: false, lastKnown: .unlocked) == .locked)
    #expect(UnlockDecision.state(isStoreBuild: true, hasEntitlement: nil, wasRevoked: false, lastKnown: .unlocked) == .unlocked)
    #expect(UnlockDecision.state(isStoreBuild: true, hasEntitlement: nil, wasRevoked: false, lastKnown: nil) == .locked)
    #expect(UnlockDecision.state(isStoreBuild: true, hasEntitlement: true, wasRevoked: true, lastKnown: nil) == .revoked)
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
