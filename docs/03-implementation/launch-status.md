# Launch status

**As of:** 2026-12-17. Tracking issue: #131. Backlog: GitHub Project 6.
Read this first when picking the work up; it says what's done, what's in flight and
what's next. Decisions live in the PRD's decision table (§11.0a) and the ADRs.

## Product

- **Name:** KeepMyMetrics (store), "Keep Metrics" (home screen). Subtitle "Your vitals,
  on your server" (confirmed). Bundle root `com.cewdesign.exporter`. Brand guide:
  `docs/02-design/10-brand.md`.
- **Model (D-08a, D-08b):** free download; Export now and the Control Centre button are
  free to every destination; a one-time US$14.99 unlock adds automatic exports
  (background wakes, observers, catch-up on open, Shortcuts). Family Sharing on.
- **Scope (D-20) and release gates (D-21):** adopted from PM-1 and PM-2.
- **Licence (D-22, ADR-0005):** FSL-1.1-ALv2, receiver Apache-2.0, spec CC0, docs
  CC-BY. Copy says "source-available", never "open source". (Merged, #186.)
- **Platforms:** iPhone only for 1.0; Mac companion in 1.1; no EU storefronts at launch.

## Built (on main)

| Area | Issue | What exists |
|---|---|---|
| Services | #42 | `Sources/AppServices` (Linux-tested); app adapters in `Apps/Exporter-iOS/Services` |
| App shell | #43 | `AppModel`, `AppEnvironment`, four-tab `RootView`, `DeepLinkRouter`; harness deleted (#56) |
| Visual system | #44, #57 | `StatusTone`, `Theme.xcassets` (light and dark), `Styles.swift`; layered `Apps/Icon/AppIcon.icon` |
| First run | #45 | `Apps/Exporter-iOS/Onboarding` |
| Status | #46 | `Apps/Exporter-iOS/Status`, `StatusDashboard`, `UserFacingFailure` |
| Destinations | #47–#49 | Files, HTTPS, Home Assistant webhook, MQTT (discovery encoder only; publishing is #204); shared test checklist |
| Unlock | #68 | `AutomationGate`, `PurchaseStore` (StoreKit 2, `OHE_STORE_BUILD` archives only) |
| Store listing | #53 | `store/en/` in the brand voice |

## Merged since 2026-10-05

Data tab (#50, #180), History (#51, #181), Settings and About (#52, #182), the FSL
relicense (#186), Swift jobs pinned to `ubuntu-24.04` (#188), and in #191 the harness
deletion with the 600-line and `@State` lint and the release-artifact string scan
(#56), demo mode with plausible values and separate output (#58) and the iCloud Drive
folder warning (#59). Localisation (#54, #192) moved `Sources/` copy to catalog keys
(ADR-0006); the data-flow explainer and scheduling copy are not migrated yet.

Also merged: #194 (category day reader, HA discovery names, Data save errors), #196 (launch
and background failures on Status, overdue-alarm gaps, scope-widening backfill), #195
(launch docs and runbooks) and #198 (screens for backfill, anchor-hold, diagnostics, OTLP).

GitHub's macOS runners are the bottleneck: run CI for one PR at a time, or jobs queue
for hours and get cancelled (rerun with `gh run rerun <id> --failed`). Text-only PRs
(docs, store copy) can merge on the Linux checks, which include `policycheck`.

## Plan and next work

The plan was re-baselined on 2026-12-17; dates and exit criteria live on #131 and the
milestones, and launch decisions on #199 until they are copied into PRD §11.0a.
D-24 is decided: Home Assistant MQTT discovery ships in 1.0 (#204).

Next engineering work is milestone **M0 Stabilize**, in this order: #201 (main green and
protected), #200 (paid AppStore build), #206 (Xcode pin), then #202, #203, #205, #207
(rejection risks), #204 (HA discovery), #208 and #209. The real-broker test (#211) and the
explanation of #8 that #204 asks for are milestone **M2 RC1 + soak**, due before the freeze. Owner actions are the `type:owner-action` issues in M0: #23 first, then #71,
#20, #21, #22.

## Conventions that bit us

- **UI tests on CI start from a fresh simulator.** Apple's Health sheet appears and must be answered (`allowHealthSheetIfShown()`). Reproduce locally with a new `simctl create` device; a reused simulator has permission already decided.
- **CI signs the UI-test build ad hoc** (`CODE_SIGN_IDENTITY=-`) so the HealthKit entitlement is present.
- **Accessibility audit:** list footers and `.secondary` text fail contrast (use `SectionFooter` and `Color.secondaryText`); an icon `Label` in a prominent button or a list row can clip; text pushed below the fold at large sizes is suppressed only below `auditFoldBottom` (#172).
- **Copy:** product screens never show `localizedDescription` (policycheck); every new UI literal goes in `Apps/Localizable.xcstrings`; device names come from `DeviceNoun`.
- **Run history persists between UI cases** on a CI shard, so populated-history layouts only appear there; a case cannot assume an empty History (the `OHE_WIPE_ON_LAUNCH` reset went with the harness).
- **Pseudo-locale plurals** render as `#@value@ %#@value@`, not doubled text.
