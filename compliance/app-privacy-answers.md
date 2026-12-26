<!--
SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
SPDX-License-Identifier: FSL-1.1-ALv2
-->

# App Privacy answers (App Store Connect)

Status: draft until keepmymetrics.com serves the policy and the owner placeholders are filled.

This sheet mirrors the App Privacy questionnaire in App Store Connect for the KeepMyMetrics
1.0 iPhone app. Enter exactly these answers, and update this file in the same change as any
answer you change there. The answers must agree with [`egress-inventory.json`](egress-inventory.json),
the three `PrivacyInfo.xcprivacy` manifests and the published policy at
<https://keepmymetrics.com/privacy/>.

Apple's definition: data is "collected" when it is sent off the device in a way that lets the
developer or its third-party partners access it for longer than needed to service the request
in real time. Data that only goes to a destination the user configures and controls is not
collected by the developer.

**Result: Data Not Collected.**

## Questionnaire

### 1. Do you or your third-party partners collect data from this app?

**Answer: No, we do not collect data from this app.**

Reasoning:

- The 1.0 app contacts no host the developer operates. The only first-party endpoint in the
  inventory, the security-advisory feed, is not reachable from 1.0: the app has no setting for
  it and never calls it (`security-advisory-feed` flow, #207).
- Health data leaves the device only through user-controlled flows: `user-local-file-export`,
  `user-https-export` and `user-mqtt-export` (Home Assistant uses the HTTPS webhook or MQTT
  path). The developer has no access to these destinations.
- There are no third-party SDKs or packages, and therefore no third-party partners.
- No analytics, advertising, tracking or crash-reporting code ships. All three privacy
  manifests declare `NSPrivacyCollectedDataTypes` empty and `NSPrivacyTracking` false.

Answering "No" skips the per-type questions. For the record, each relevant category is below.

### Per-category check

| Category | Collected? | Why |
|---|---|---|
| Health & Fitness | No | Read on device and sent only to the user's own destinations. Never sent to the developer. |
| Contact Info | No | The app has no account, sign-in or contact form. Support email is sent by the user from their own mail app, outside the app. |
| Identifiers | No | No user, device or advertising identifier is sent to the developer. |
| Purchases | No | The unlock uses StoreKit only (`Apps/Exporter-iOS/Purchase/PurchaseStore.swift`), with no developer server. Apple processes the purchase; the developer receives only Apple's sales reports. |
| Usage Data | No | No analytics. |
| Diagnostics | No | No crash reporter. The Diagnostics report is built on device, shown in full, and leaves the phone only if the user shares it through the iOS share sheet. |
| Location, Financial Info, Contacts, User Content, Browsing/Search History, Sensitive Info, Other | No | Not accessed, or not sent to the developer. |

### 2. Tracking

**Answer: No tracking.** No data is linked with third-party data for advertising, and no data
is shared with data brokers. `NSPrivacyTrackingDomains` is empty in every manifest. No App
Tracking Transparency prompt is needed.

## Points to confirm before submitting

These hold for 1.0, but check them against the archived build and Apple's current guidance:

1. **Xcode privacy report.** Generate the report from the release archive and confirm it lists
   no collected data types and no tracking domains.
2. **Apple-collected data.** Crash logs and App Analytics that Apple shares when the user turns on
   Share With App Developers are collected by Apple, not by the app. Confirm Apple's current
   guidance still treats these as not requiring disclosure.
3. **Support email.** Email the user chooses to send is outside the app and not part of this
   questionnaire. The privacy policy covers it.
4. **Advisory feed (1.0.1).** Before any build that can fetch the advisory feed ships, revisit
   question 1. "Data Not Collected" then holds only if the advisory host keeps no logs the
   developer can access (see `appPrivacyLabelAssessment.basis` in the inventory).
5. **Any new flow.** A new endpoint, SDK, destination, payload field or telemetry collector
   requires updating the inventory, this sheet and the privacy policy in the same change.
