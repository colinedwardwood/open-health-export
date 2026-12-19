// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import AppServices
import Testing

/// Answers each prompt when the test says so.
@MainActor
private final class HeldPrompt: UserPresenceAuthenticating {
    private var pending: [CheckedContinuation<Bool, Never>] = []
    private(set) var prompts = 0

    func authenticate(reason _: String) async -> Bool {
        prompts += 1
        return await withCheckedContinuation { pending.append($0) }
    }

    func answer(_ value: Bool) {
        pending.removeFirst().resume(returning: value)
    }

    var waiting: Bool { !pending.isEmpty }
}

@MainActor
private func settle(until condition: () -> Bool) async {
    for _ in 0 ..< 1000 where !condition() {
        await Task.yield()
    }
}

/// SEC-11: a prompt answered after the app left the foreground must not unlock it.
@MainActor
@Test func aPromptAnsweredAfterBackgroundingLeavesTheGateLocked() async {
    let prompt = HeldPrompt()
    let gate = AppPrivacyGate(authenticator: prompt)
    gate.prepare(enabled: true)
    let unlock = Task { await gate.authenticateIfNeeded(enabled: true) }
    await settle { prompt.waiting }
    gate.lockIfEnabled(true)
    prompt.answer(true)
    #expect(await unlock.value == false)
    #expect(gate.state == .locked)
}

/// A second caller waits for the prompt on screen instead of being refused or
/// showing another one.
@MainActor
@Test func concurrentUnlocksShareOnePrompt() async {
    let prompt = HeldPrompt()
    let gate = AppPrivacyGate(authenticator: prompt)
    gate.prepare(enabled: true)
    let first = Task { await gate.authenticateIfNeeded(enabled: true) }
    await settle { prompt.waiting }
    let second = Task { await gate.authenticateIfNeeded(enabled: true) }
    await settle { false }
    prompt.answer(true)
    #expect(await first.value)
    #expect(await second.value)
    #expect(prompt.prompts == 1)
    #expect(gate.state == .unlocked)
}

@MainActor
@Test func aDeniedPromptKeepsTheGateLocked() async {
    let prompt = HeldPrompt()
    let gate = AppPrivacyGate(authenticator: prompt)
    gate.prepare(enabled: true)
    let unlock = Task { await gate.authenticateIfNeeded(enabled: true) }
    await settle { prompt.waiting }
    prompt.answer(false)
    #expect(await unlock.value == false)
    #expect(gate.state == .locked)
    #expect(gate.authenticationFailed)
}
