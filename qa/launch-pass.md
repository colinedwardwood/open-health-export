# KeepMyMetrics manual launch pass

One person runs this once per release candidate (RC), on the build that goes to
TestFlight, before that RC is promoted. It is the checklist #78 executes. It sits
beside the protocols that have their own validators: the R-87 device pass
(`qa/device-pass/PROTOCOL.md`), the R-33 backup scan (`qa/encrypted-backup/PROTOCOL.md`),
the energy run (`qa/energy-protocol.md`) and the soak (`qa/soak/PROTOCOL.md`). Run
those as written and link their results here. Don't repeat them.

Scope is the 1.0 launch scope in PRD §11.0a: D-15 (iPhone-only) and D-20 (Must,
Should, Won't), plus the 2026-12-17 launch re-review decisions D-23 to D-41, which
#243 records there. Not in 1.0: OTLP (Debug builds only), the security-notice feed,
iCloud Drive folders for Files (refused), Time Sensitive notices, removing a single
network destination, an iPad layout, and the Mac companion.

Items marked **(non-blocking)** cover D-20 "Should" features (raw-history backfill, app
lock, Live Activity, settings-file import, Control Centre control, more languages) and
iPad compatibility mode. Only Control Centre and app lock have items here; for each other
Should feature, record `n/a` in the results if the RC doesn't contain it, or add an item. Run them if the RC contains the feature; a
`fail` there gets an issue but doesn't by itself stop the RC. Every other item is
launch-blocking.

## Rules for evidence

- No health values, source app names, screenshots of Health, credentials, broker or
  server hostnames, device names, UDIDs or serials. Write "LAN broker", "public HTTPS
  endpoint", "REF-A".
- Each item gets `pass`, `fail`, `blocked` or `not-applicable`, plus an evidence
  reference: an issue or PR link, an artifact digest, or a private-record id.
  `not-applicable` needs a scope reason. `blocked` and `fail` are not passes.
- A `fail` gets an issue, linked in the result row, before the RC is promoted.
- Delivery is at-least-once everywhere. A check that says data arrives passes when nothing
  is lost and every repeat carries the batch id it was first sent with. A receiver that
  deduplicates (the reference receiver, Home Assistant state) shows one copy; an
  append-only one (a folder, a plain HTTPS endpoint that ignores the idempotency key) may
  keep repeats. A repeated batch is never by itself a `fail`.
- Use a test Health store or synthetic data on test devices. Never export the owner's
  real health data to a shared or recorded destination.

## Devices

| Label | What | Used for |
|---|---|---|
| REF-A | Current iPhone (iPhone 15 Pro class) on the newest iOS 26.x, paired Apple Watch | Everything unless noted |
| REF-B | iPhone 11, the oldest device iOS 26 supports | Section 3.1 |
| REF-C | A12 iPhone (XR, XS or XS Max) on iOS 18.x, the deployment floor (D-05) | Section 9.1 |
| iPad | Any iPad or the iPad simulator, running the iPhone app in compatibility mode (D-15: no iPad layout in 1.0, but the iPhone app can still be installed there) | Section 9.2 |

## 1. First run

- [ ] 1.1 Clean install from TestFlight. Onboarding reads correctly and calls the device an iPhone.
- [ ] 1.2 Health permission: grant all, then (after reinstall) grant some, then deny all. Each state is described accurately, and nothing claims data was sent when none was read.
- [ ] 1.3 Health permission is requested before any data screen that needs it, and the purpose strings match what 1.0 does.
- [ ] 1.4 The Data screen lists the Core Daily preset. Sensitive types stay off until opted in.
- [ ] 1.5 Status with no destination says what to do next, not "Exported".
- [ ] 1.6 iOS 27 Health history choice (#254): on a clean install, take All Recorded Data and Future Data, export, and confirm samples older than 30 days arrive. Reinstall, take Past 30 Days and Future Data, and record what Status says and whether Settings > Health > Data Access can widen the choice without a reinstall.

## 2. Destinations

For each destination: set it up, use test-before-enable, run a manual export, check the
receiver got the records, then check Status, History and the widget agree.

- [ ] 2.1 Files: a folder On My iPhone gets NDJSON files. An iCloud Drive folder is refused with an explanation and doesn't appear in the listing (D-39).
- [ ] 2.2 HTTPS to a public endpoint with a valid certificate: delivery succeeds and nothing is lost (repeats allowed; see the delivery rule above).
- [ ] 2.3 HTTPS certificate change: change the server's certificate (new key). The app stops, says the identity changed, and only resumes after you accept it. No silent retry to the new identity.
- [ ] 2.4 Home Assistant webhook on the LAN: the automation receives the feed. The setup copy says it creates no sensors by itself.
- [ ] 2.5 MQTT with username/password over TLS (`mqtts://`): batches arrive on the topic. A wrong password fails test-before-enable with a clear reason and no secret in the message.
- [ ] 2.6 MQTT with Home Assistant discovery, against the two pinned HA versions in `.github/workflows/container-contracts.yml` (oldest and current; record each exact version): the device and sensors appear; read back `unit_of_measurement`, `device_class`, `state_class` and state precision for each enabled metric that discovery publishes (R-89, QA-12). Discovery publishes only the metrics `MetricCatalog` marks `hasDailyTotal`; others, such as category and characteristic metrics, get no entity by design, so their absence doesn't fail the item. Each published metric has one entity. The whole of 2.6 needs HA discovery from #204 (PR #224) in the RC; mark `blocked` if the RC predates it. After midnight, a cumulative metric's daily-total sensor (`sum`, P1D) moves to the new day's total (0, or the first samples) instead of keeping yesterday's; a non-cumulative metric's hourly sensor (`mean`, PT1H) keeps updating each hour across midnight. Yesterday's values stay in Home Assistant's history and statistics.
- [ ] 2.6a Long-term statistics: after at least one hour of HA's statistics compilation, `recorder/statistics_during_period` returns rows for each sensor discovery published: every daily-total (`sum`, P1D) sensor and every hourly (`mean`, PT1H) sensor (R-89). Record the sensor count and row count for each kind, not the values.
- [ ] 2.6b Restart Home Assistant (both pinned versions): every entity comes back from the retained discovery config without a new export, and the next export updates its state.
- [ ] 2.7 MQTT broker restart during delivery: nothing is lost. The batch is retried; QoS 1 is at-least-once, so a repeat is allowed under the delivery rule above (R-90). Record the broker version, when the restart happened relative to the publish, when History shows the retried run delivered, and how many repeated batches the receiver saw.
- [ ] 2.8 Delete everything with MQTT discovery configured: the HA device disappears from Home Assistant (R-43). Discovery removal (an empty retained config for each published entity) ships with HA discovery in PR #224 for #204; mark `blocked` if the RC predates it.
- [ ] 2.9 A new destination added after earlier exports offers to send earlier history, and backfill works without a purchase (D-33).

## 3. Background and system triggers

- [ ] 3.1 Overnight, locked, on charger and off (REF-A and REF-B; REF-C too under 9.1). Health data can't be read while the device is locked, so: while locked, Status shows exports waiting for unlock and never a success or a failure it didn't have; after the first unlock, the catch-up export delivers on the next background wake or, at the latest, when the app is opened (catch-up on open, D-08b). Record the wake count, the waiting state, which of the two delivered the catch-up and when, not values.
- [ ] 3.2 Shortcuts "Export now": asks for device unlock when the device is locked, then exports once. Shortcuts are part of the unlock (D-08b): on a locked purchase state (before buying, or after 6.4 revokes it) the Shortcut is refused with a message saying so and nothing is exported.
- [ ] 3.2a **(non-blocking)** The Control Centre control: same as 3.2.
- [ ] 3.3 The app's export link (its URL scheme is in `Apps/Exporter-iOS/Info.plist`): a second link within a minute doesn't start another export (the link throttle from #115; mark `blocked` if the RC predates it).
- [ ] 3.3a **(non-blocking)** With the app lock (privacy gate) on, the export link requires authentication first.
- [ ] 3.4 Low Power Mode and a metered network with "unmetered only" set: the app waits and says why, then sends once conditions allow.
- [ ] 3.5 Airplane mode mid-export: the run ends as failed or partial, never "success". Turning the network back on delivers the rest.
- [ ] 3.6 Kill during export (swipe up from the app switcher while a manual export runs): on relaunch nothing is lost (repeats allowed under the delivery rule above), and Status shows the interrupted run correctly.
- [ ] 3.7 Overdue alarm: stop a destination receiving for longer than its threshold. Status turns overdue, and the overdue notification fires if notifications are allowed.

## 4. Upgrade and reinstall

- [ ] 4.1 Upgrade from the previous released App Store version (its store migrated by real use, with destinations configured); for the first release, which has none, upgrade from the previous RC and record `first release`. Also upgrade from the previous RC when it differs. In each case: they keep working with no re-setup, and export state carries over (no full re-send, no gap).
- [ ] 4.2 Delete everything, then delete the app and reinstall, as `docs/03-implementation/uninstall-and-data-removal.md` says: the app starts clean with no destinations or credentials. Re-adding a destination sends history again; repeats are allowed under the delivery rule above.
- [ ] 4.2a Delete the app *without* Delete everything, then reinstall: `pass` when no earlier credential is used until the person sets that destination up again; `fail` otherwise, with an issue filed. App deletion alone isn't relied on to remove Keychain items, so also record whether any destination is shown; that by itself doesn't fail the item.
- [ ] 4.3 Encrypted backup scan and restore per `qa/encrypted-backup/PROTOCOL.md` (R-33). Link the result.

## 5. Privacy and deletion

- [ ] 5.1 **(non-blocking)** App lock on: the app locks when backgrounded, and a late Face ID answer after backgrounding doesn't unlock it.
- [ ] 5.2 Delete everything: destinations, credentials, history and queued batches are gone; the app returns to first run.
- [ ] 5.3 Network capture of a full session (Files only, then with one network destination): no connection the app makes goes to a host the user didn't add, and none goes to a host of ours. System traffic the OS makes for the app (DNS, OCSP/CRL, certificate transparency, App Store) is out of scope; list it in the result rather than failing the item.

## 6. Purchase (sandbox)

- [ ] 6.1 Locked state: automatic exports are gated as described; manual export and backfill stay free.
- [ ] 6.2 Purchase at US$14.99 in the sandbox: unlocks immediately and survives relaunch.
- [ ] 6.3 Restore purchases on a second sandbox device (or after reinstall).
- [ ] 6.4 Family Sharing: a family member's device gets the unlock. Revoking sharing re-locks it.

## 7. Accessibility and appearance

- [ ] 7.1 Dark mode: every tab and every setup sheet. No unreadable text.
- [ ] 7.2 AX5 Dynamic Type: no truncated actions or overlapping text on Status, Destinations, setup sheets and the paywall.
- [ ] 7.3 VoiceOver smoke: complete first run, add a Files destination, run an export and read Status with VoiceOver only.
- [ ] 7.4 Full manual VoiceOver pass per #55 (launch-blocking under D-21): `pass` only with that pass's result for this build linked here.

## 8. Widget and History

- [ ] 8.1 The widget shows the last successful export and turns overdue on time. It never shows health values on the lock screen.
- [ ] 8.2 History lists each run with the correct outcome and per-destination detail.

## 9. Older OS and iPad

- [ ] 9.1 REF-C on iOS 18.x: sections 1.1, 1.2, 2.1, 2.2 and 3.1 pass.
- [ ] 9.2 **(non-blocking)** iPad compatibility mode (simulator is fine): first run, add a Files destination, export. Nothing is cut off or unusable, and copy says "iPad".

## 10. Diagnostics, demo mode and reconcile

- [ ] 10.1 Diagnostic bundle (R-26): the preview renders every byte that will be shared, and Share can't be reached until the end of the preview is reached. The bundle covers the greater of the last 30 runs or 24 hours. It holds no health values, credentials, hostnames or device names (spot-check the files).
- [ ] 10.2 Demo mode: the demo export writes only synthetic data, each batch is marked as demo (`"demo": true`), and the app labels it as demo wherever it shows it.
- [ ] 10.3 Reconcile: edit or delete a sample in Health for a day already sent, then export. The receiver gets the corrected daily total. Deletion is best-effort (R-05): record whether the deleted sample arrived as a tombstone, and if Health gave no deletion callback, that the day's total still converged after reconcile.

## 11. Linked protocols

- [ ] 11.1 R-87 device pass: result validated with `qa/device-pass/validate.py`.
- [ ] 11.2 Energy: one 24-hour run per `qa/energy-protocol.md`. The protocol sets no threshold, so `pass` means the full 24 hours ran on this build and the result is linked; a run cut short is `fail` and is repeated.
- [ ] 11.3 R-88 soak per `qa/soak/PROTOCOL.md`: `pass` only with a completed, validated 21-day result for the shipped binary. Under D-35, a change to the shipped binary's behaviour restarts the 21 days; a copy- or asset-only change since the soaked build needs a 72-hour mini-soak and a green UI suite instead, linked here. A soak or mini-soak still running is `blocked`, with the reason. The RC can't go to release until this is `pass`.

## Results template

Copy this into the RC's release issue (or a comment on #78). Don't commit filled-in
results to the repository.

```markdown
### Launch pass: RC<n>, build <number>

- Operator: <handle>
- Dates (UTC): <start> to <end>
- REF-A: <model>, iOS <build>, Watch <model>, watchOS <build>
- REF-B: <model>, iOS <build>
- REF-C: <model>, iOS <build>
- iPad: <device or simulator>, iPadOS <build>
- Home Assistant: <oldest exact version>, <current exact version>
- MQTT broker: <name and exact version>
- Broker restart (2.7): <restart timing>, <retry count>, <repeated batches seen>

| Item | Result | Evidence | Issue if failed |
|---|---|---|---|
| 1.1 | | | |
| 1.2 | | | |
| 1.3 | | | |
| 1.4 | | | |
| 1.5 | | | |
| 2.1 | | | |
| 2.2 | | | |
| 2.3 | | | |
| 2.4 | | | |
| 2.5 | | | |
| 2.6 | | | |
| 2.6a | | | |
| 2.6b | | | |
| 2.7 | | | |
| 2.8 | | | |
| 2.9 | | | |
| 3.1 | | | |
| 3.2 | | | |
| 3.2a | | | |
| 3.3 | | | |
| 3.3a | | | |
| 3.4 | | | |
| 3.5 | | | |
| 3.6 | | | |
| 3.7 | | | |
| 4.1 | | | |
| 4.2 | | | |
| 4.2a | | | |
| 4.3 | | | |
| 5.1 | | | |
| 5.2 | | | |
| 5.3 | | | |
| 6.1 | | | |
| 6.2 | | | |
| 6.3 | | | |
| 6.4 | | | |
| 7.1 | | | |
| 7.2 | | | |
| 7.3 | | | |
| 7.4 | | | |
| 8.1 | | | |
| 8.2 | | | |
| 9.1 | | | |
| 9.2 | | | |
| 10.1 | | | |
| 10.2 | | | |
| 10.3 | | | |
| 11.1 | | | |
| 11.2 | | | |
| 11.3 | | | |
| Should: raw-history backfill | | | |
| Should: Live Activity | | | |
| Should: settings-file import | | | |
| Should: more languages | | | |

Summary: <n> pass, <n> fail, <n> blocked, <n> not-applicable. Non-blocking failures: <issues>. Promote: yes / no.
```
