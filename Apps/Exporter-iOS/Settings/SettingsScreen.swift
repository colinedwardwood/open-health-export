// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import AppServices
import CoreDomain
import CorrectnessEngine
import SwiftUI
import UIKit

/// #52: Settings. Engineering controls are not reachable from here or anywhere else in
/// the app (#56).
struct SettingsScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(\.services) private var services
    @AppStorage(SettingKey.appPrivacyGateEnabled.rawValue) private var appLock = false
    @State private var canOfferAlerts = false
    @State private var confirmingWipe = false
    @State private var wipeInventory: WipeInventory?
    @State private var message: String?
    @State private var showsSample = false
    @State private var dailyTotalsZone: String?
    @State private var confirmingZoneChange = false
    @State private var zoneChangeError: UserFacingErrorObject?

    var body: some View {
        List {
            UnlockSection()

            Section {
                if canOfferAlerts {
                    Button("Get alerts for failures") {
                        Task { canOfferAlerts = !(await LocalUserNotifier().requestAlerts()) }
                    }
                    .accessibilityIdentifier("settings-alerts")
                }
                Button("Notification settings") {
                    if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
            } header: {
                SectionTitle("Notifications")
            } footer: {
                SectionFooter("Failures and overdue exports arrive quietly in Notification Centre until you ask for alerts.")
            }

            Section {
                Toggle("Lock with Face ID or passcode", isOn: Binding(
                    get: { appLock },
                    set: { on in
                        if on {
                            Task {
                                // Turning the lock on proves the person can open it.
                                if await model.privacyGate.authenticateIfNeeded(enabled: true) {
                                    appLock = true
                                    message = nil
                                } else {
                                    message = "The lock wasn't turned on because authentication didn't finish."
                                }
                            }
                        } else {
                            appLock = false
                            model.privacyGate.prepare(enabled: false)
                        }
                    }
                ))
                .accessibilityIdentifier("settings-app-lock")
                if let message {
                    Text(message).foregroundStyle(.secondaryText)
                }
                DisclosureGroup("If someone else set this up") {
                    Text("iOS can hide this app. We can't prevent that, and there's no stealth mode, alternate icon or second name. Check Settings → Apps → Hidden Apps, Screen Time, Battery, and your App Store purchase history.")
                    Link("Apple's Personal Safety guide", destination: URL(string: "https://support.apple.com/guide/personal-safety/lock-or-hide-apps-on-your-iphone-ipsd0be4c185/web")!)
                }
                .accessibilityIdentifier("settings-someone-else")
            } header: {
                SectionTitle("Privacy and security")
            } footer: {
                SectionFooter("The lock protects this screen only; exports keep running.")
            }

            Section {
                NavigationLink(value: AppRoute.backfill()) {
                    Text("Send earlier history")
                }
                .accessibilityIdentifier("settings-backfill")
            } footer: {
                SectionFooter("Sends past Health data to your destinations, newest days first. Exports of new data carry on as usual.")
            }

            if let pinned = dailyTotalsZone, pinned != Self.currentZone {
                Section {
                    Text(copy: DayZoneCopy.pinned(Self.zoneName(pinned)))
                    Button {
                        confirmingZoneChange = true
                    } label: {
                        Text(copy: DayZoneCopy.action(Self.currentZoneName))
                    }
                    .accessibilityIdentifier("settings-daily-totals-zone")
                    if let zoneChangeError {
                        ErrorCard(error: zoneChangeError, identifier: "settings-daily-totals-zone-error")
                    }
                } header: {
                    SectionTitle(copy: DayZoneCopy.header)
                } footer: {
                    Text(copy: DayZoneCopy.footer).foregroundStyle(Color.secondaryText)
                }
            }

            Section {
                Button("Try with sample data") { showsSample = true }
                    .accessibilityIdentifier("settings-sample-data")
            } footer: {
                SectionFooter("Exports made-up values to a private folder. Nothing is read from Apple Health or written to your archive.")
            }

            Section {
                Button(role: .destructive) {
                    Task {
                        wipeInventory = await AppStatus.transparency.wipeInventory()
                        confirmingWipe = true
                    }
                } label: {
                    Text(copy: WipeCopy.title)
                }
                .accessibilityIdentifier("settings-delete-everything")
            }

            Section {
                Link(destination: About.privacyPolicy.url) { Text(copy: About.privacyPolicy.title) }
                    .accessibilityIdentifier("settings-privacy-policy")
                NavigationLink("Diagnostics") { DiagnosticsScreen() }
                    .accessibilityIdentifier("settings-diagnostics")
                NavigationLink("About KeepMyMetrics") { AboutScreen() }
                    .accessibilityIdentifier("settings-about")
            }
        }
        .navigationTitle("Settings")
        .sheet(isPresented: $showsSample) { SampleDataScreen() }
        .task { canOfferAlerts = await LocalUserNotifier().canOfferAlerts() }
        .task { dailyTotalsZone = try? await services.export.dailyTotalsZone() }
        .confirmationDialog(
            DayZoneCopy.confirmTitle(Self.currentZoneName).resolved,
            isPresented: $confirmingZoneChange,
            titleVisibility: .visible
        ) {
            Button {
                Task {
                    do {
                        zoneChangeError = nil
                        try await services.export.useCurrentZoneForDailyTotals()
                        dailyTotalsZone = Self.currentZone
                    } catch {
                        zoneChangeError = UserFacingFailure.object(for: error, destinationLabel: "your destinations")
                    }
                }
            } label: {
                Text(copy: DayZoneCopy.action(Self.currentZoneName))
            }
            .accessibilityIdentifier("settings-daily-totals-zone-confirm")
        } message: {
            Text(copy: DayZoneCopy.confirmMessage)
        }
        .confirmationDialog(WipeCopy.confirmTitle.resolved, isPresented: $confirmingWipe, titleVisibility: .visible) {
            Button("Delete everything", role: .destructive) {
                Task {
                    try? await services.export.wipeEverything()
                    model.didDeleteEverything()
                }
            }
            .accessibilityIdentifier("settings-delete-confirm")
        } message: {
            Text(wipeMessage)
        }
    }

    private static var currentZone: String { TimeZone.current.identifier }
    private static var currentZoneName: String { zoneName(currentZone) }

    /// The zone as people know it ("Japan Time"), falling back to its identifier.
    private static func zoneName(_ identifier: String) -> String {
        TimeZone(identifier: identifier)?.localizedName(for: .generic, locale: .current) ?? identifier
    }

    private var wipeMessage: String {
        let paragraphs: [LocalizedCopy?] = [
            wipeInventory.map(WipeCopy.counts),
            WipeCopy.receivedLimit,
            WipeCopy.healthLimit,
            WipeCopy.healthPath,
        ]
        return paragraphs.compactMap { $0?.resolved }.joined(separator: "\n\n")
    }
}

/// #52: who made this, under what licence, and where its source is (ADR-0005).
struct AboutScreen: View {
    var body: some View {
        let identity = BuildIdentity.current
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        List {
            Section {
                Text(copy: About.copyright)
                    .accessibilityIdentifier("about-copyright")
                Text(copy: About.licence)
                Text(copy: About.warranty).foregroundStyle(.secondaryText)
                Text(copy: About.medical).foregroundStyle(.secondaryText)
            }
            Section {
                Link(destination: About.sourceLink(commit: identity.sourceCommit)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Source code for this version")
                        Text(copy: About.versionLine(version: version, build: build, commit: identity.sourceCommit))
                            .metadata()
                    }
                }
                .accessibilityIdentifier("about-source")
                ForEach(About.links) { link in
                    Link(destination: link.url) { Text(copy: link.title) }
                }
                NavigationLink("Acknowledgements") { NoticesScreen() }
                    .accessibilityIdentifier("about-acknowledgements")
            }
        }
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
        // A reading page: the tab bar would cover and fade its last links.
        .toolbar(.hidden, for: .tabBar)
    }
}

/// The NOTICE file shipped in the bundle: third-party licences and attributions.
struct NoticesScreen: View {
    var body: some View {
        ScrollView {
            Text(Self.notice)
                .font(.footnote.monospaced())
                .accessibilityIdentifier("acknowledgements-body")
                .textSelection(.enabled)
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle("Acknowledgements")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
    }

    static var notice: String {
        guard let url = Bundle.main.url(forResource: "NOTICE", withExtension: nil),
              let text = try? String(contentsOf: url, encoding: .utf8)
        else { return "The notices file is missing from this build." }
        return text
    }
}
