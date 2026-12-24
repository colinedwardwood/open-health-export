// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import AppServices
import SwiftUI

/// #68: the unlock in Settings. What it adds, its price, Buy and Restore. Mockup:
/// design canvas board 8.
struct UnlockSection: View {
    @State private var store = PurchaseStore.shared

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text(store.state.isUnlocked ? "Automatic exports are on" : "Unlock automatic exports")
                    .font(.headline)
                Text(copy: UnlockDecision.summary(store.state))
                    .foregroundStyle(.secondaryText)
                    .accessibilityIdentifier("unlock-summary")
            }
            .accessibilityElement(children: .combine)
            if !store.state.isUnlocked {
                // In a stack, as Export now is: a prominent button as a bare list row
                // doesn't scale with Dynamic Type.
                VStack(spacing: 12) {
                    UnlockBuyButton(store: store, prominent: true, identifier: "unlock-buy")
                }
                .padding(.vertical, 4)
                Button("Restore purchase") { Task { await store.restore() } }
                    .accessibilityIdentifier("unlock-restore")
            }
            UnlockMessage(store: store)
        } footer: {
            if store.state != .sourceBuild {
                SectionFooter("One payment, no subscription. Family Sharing is included. Updates are never part of the unlock.")
            }
        }
    }
}

/// Buy, with the App Store's localized price once StoreKit has it.
struct UnlockBuyButton: View {
    let store: PurchaseStore
    let prominent: Bool
    let identifier: String

    var body: some View {
        let button = Button {
            Task { await store.purchase() }
        } label: {
            Text(store.displayPrice.map { "Unlock for \($0)" } ?? "Unlock")
                .frame(maxWidth: .infinity)
        }
        .controlSize(.large)
        .disabled(store.purchasing)
        .accessibilityIdentifier(identifier)
        // Wherever it appears, the button fetches its own price.
        .task { await store.loadProduct() }
        if prominent {
            button.buttonStyle(.borderedProminent)
        } else {
            button.buttonStyle(.bordered)
        }
    }
}

/// What the last Buy or Restore said, wherever the unlock is offered.
struct UnlockMessage: View {
    let store: PurchaseStore

    var body: some View {
        if let message = store.message {
            Text(message)
                .foregroundStyle(.secondaryText)
                .accessibilityIdentifier("unlock-message")
        }
    }
}
