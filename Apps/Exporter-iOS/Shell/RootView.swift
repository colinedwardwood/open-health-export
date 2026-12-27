// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import AppServices
import SwiftUI

/// The product app's root: four tabs, one navigation stack each, with the privacy
/// lock over everything (#43). Screens are filled in by #45–#52.
struct RootView: View {
    @State private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase

    init(authenticator: any UserPresenceAuthenticating) {
        #if DEBUG
        UITestFixtures.applyLaunchResets()
        #endif
        _model = State(initialValue: AppModel(authenticator: authenticator))
    }

    var body: some View {
        ZStack {
            TabView(selection: $model.selectedTab) {
                Tab("Status", systemImage: "checkmark.circle", value: AppTab.status) {
                    stack(.status) { StatusScreen() }
                }
                Tab("Data", systemImage: "chart.bar", value: AppTab.data) {
                    stack(.data) { DataScreen() }
                }
                Tab("Destinations", systemImage: "arrow.right.to.line", value: AppTab.destinations) {
                    stack(.destinations) { DestinationsScreen() }
                }
                Tab("History", systemImage: "clock", value: AppTab.history) {
                    stack(.history) { HistoryScreen() }
                }
            }
            .tabViewStyle(.sidebarAdaptable)
            .environment(model)
            // The lock covers the screen, and VoiceOver and automation still read what
            // is under it unless it is hidden from them too (SEC-29).
            .accessibilityHidden(model.isLocked)

            if model.isLocked {
                PrivacyLockScreen(gate: model.privacyGate) {
                    Task { await model.unlock() }
                }
            }
        }
        .fullScreenCover(item: $model.onboarding) { onboarding in
            OnboardingFlow(resuming: onboarding.resuming) { next in
                model.finishOnboarding(then: next)
            }
        }
        .task { await model.start() }
        .onOpenURL { model.route($0) }
        .onChange(of: scenePhase) { _, next in
            if next == .active {
                Task { await model.sceneBecameActive() }
            } else {
                model.sceneLeftForeground()
            }
        }
    }

    private func stack(_ tab: AppTab, @ViewBuilder root: () -> some View) -> some View {
        NavigationStack(path: Binding(
            get: { model.paths[tab] ?? [] },
            set: { model.paths[tab] = $0 }
        )) {
            root()
                .navigationDestination(for: AppRoute.self) { route in
                    RouteScreen(route: route)
                }
        }
    }
}

/// One screen per pushable route.
private struct RouteScreen: View {
    let route: AppRoute

    var body: some View {
        switch route {
        case let .destination(id):
            DestinationDetailScreen(destinationID: id)
        case let .destinationError(id, archetype):
            DestinationErrorScreen(destinationID: id, archetype: archetype)
        case .settings:
            SettingsScreen()
        case let .backfill(range):
            BackfillScreen(startingWith: range)
        }
    }
}
