# Release and rollout

## Before the tag

1. Open the release issue (`.github/ISSUE_TEMPLATE/release.yml`) and fill every section with
   linked evidence. Leave a gate unticked if you cannot truthfully tick it.
2. Fold the changelog (below).
3. Confirm `README.md` maintenance status and the supported-OS matrix are current
   (`scripts/validate-release.py` checks them).
4. Record the last-good tag and its `BUILDINFO` (see `PROVENANCE.md` for whether those exist yet) for
   roll-forward.
5. Cooling-off: solo cooling-off per the [README solo substitutes](README.md#solo-substitutes-for-two-person-controls). Record both times.
6. Verification from a second machine: fresh clone, `swift run policycheck`, and
   `./scripts/build-from-source.sh`. Paste the output into the release issue. If the release
   publishes attestations, run `gh attestation verify` from that machine too.

### Fold the changelog

1. Read `changes/unreleased/` and write the user-facing entry in `CHANGELOG.md` under
   `## <version> - <date>`. Plain words, no internal IDs, nothing a user cannot see.
2. Update `store/en/whats-new.txt` from that entry. App Store Connect allows 4000 characters;
   check with `wc -m store/en/whats-new.txt` and keep it well under. `swift run policycheck`
   scans it against the medical-claim denylist.
3. Move the folded fragments to `changes/archive/<version>/` (git keeps history) so
   `changes/unreleased/` is empty at tag time. No CI check reads that directory's emptiness today.

## Archive and upload

Only the `AppStore` configuration ships: it compiles the paywall (`OHE_STORE_BUILD`) and
sets `MARKETING_VERSION` 1.0.0. Debug, Release and from-source builds stay unlocked.

1. On the release machine, from a clean clone of `main` with the pinned Xcode
   (`.xcode-version`, version and build) selected:
   ```
   sudo xcode-select -s "$(scripts/select-xcode.sh)"                # once, if another is selected
   security unlock-keychain ~/Library/Keychains/login.keychain-db   # once per SSH session
   ./scripts/archive-appstore.sh                                     # --no-upload to stop before upload
   ```
2. The script refuses a dirty tree, another Xcode version or build, or a commit not on `origin/main`. The build
   number is the commit count (`scripts/version-settings.sh`), so each archive needs a new
   commit on `main`.
3. Before uploading it runs `scripts/check-appstore-build.sh` on the exported IPA: store
   condition on app and widget, version 1.0.0, matching build and a clean commit stamp,
   StoreKit linked, Apple Distribution signature, HealthKit with background delivery and the
   App Group. A failure stops the upload. Paste its last line into the release issue.
4. Machine setup it needs (not in the repo): an App Store Connect API key in
   `~/.appstoreconnect/private_keys/`, `~/.appstoreconnect/ohe-release.env` with
   `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_PATH` and `DEVELOPMENT_TEAM`, and two App Store
   provisioning profiles named `<bundle id> AppStore` for the app and the widget. Signing is
   manual because automatic signing needs a registered device for its development profile.

## Release and the first week

A first version has no phased release (D-34), and an update only gets one if you turn it on
when you submit it. For 1.0 the controls are:

- **Manual release.** Choose "Manually release this version" when you submit. Approval does not
  make the app live; pressing Release does. Press it only after the cooling-off.
- **A quiet first week.** No launch posts, press or community announcements until the day-7
  check below has passed (the #107 launch plan starts in week 2). Fewer people install while you are
  still finding the first problems.
- **Remove from sale.** In App Store Connect, Pricing and Availability. It stops new
  downloads only: installed copies keep working and nothing is removed from devices.
- **A fixed build with an expedited review.** See "Expedited review" below.

The numbers below are counts, because at 1.0 volume Organizer percentages mean nothing (one
crash among 40 sessions is 97.5 % crash-free). They are fixed in advance: don't change them
after release day. Count from App Store Connect (Xcode Organizer crashes, TestFlight feedback),
the support mailbox, GitHub issues and App Store reviews.

**Remove from sale and ship a fix if any of these is true:**

- Any credible report of data loss, duplicated or wrong exported data, or data sent to a
  destination the user did not choose. One report is enough. Credible means a reproduction, a
  ledger or History screenshot, or a receiver-side record.
- A launch crash: the app crashes before its first screen, on two or more devices, or once on
  a device you can reproduce it on.

**Ship a fix (stay on sale) if any of these is true:**

- The same crash signature from two or more devices, outside launch.
- Three or more reports of the same failure from different people in one week (support email,
  issues, reviews and TestFlight feedback together), such as exports that never run in the
  background.
- An iOS update breaks HealthKit access or background delivery (`incident.md`).

**Cadence:** check every day for the first 7 days, then on working days. Write the counts in
the release issue each day, with the date the Organizer figures cover (they lag a day or
two). Decide within 24 hours of a criterion being met: act, or record in the release issue why
the signal was a false alarm.

**Halting never means reverting.** Apple does not return users to an older build. Ship a fixed
build, update `docs/support/known-issues.md`, and follow `incident.md`. Put the app back on sale
when the fix is live.

For 1.0.1 onwards, turn on phased release for automatic updates when you submit, and add
"pause the phased release" as the first step of each criterion above. Record 1.0's first-week
counts in the release issue as the baseline for 1.0.1.

### Expedited review

Use it for a fix to a criterion above, never for a feature. Apple decides each request and
can refuse; asking for routine releases makes the next one harder to justify.

1. Build the fix from a new commit on `main` with a new build number (see "Archive and
   upload"). The cooling-off may shrink to the time it takes to re-read the diff; record both
   times.
2. Submit the version for review, choosing manual release again.
3. Ask at <https://developer.apple.com/contact/app-store/?topic=expedite>. Say what breaks for
   users, which versions, and what the build changes, in a few lines, with no Health values.
4. Write the request date and Apple's reply in the release issue. If Apple refuses, the fix
   waits for normal review: keep the app off sale meanwhile if a "remove from sale" criterion
   was met.

## After the first week

- Day 7 and day 30: write a short note in the release issue (counts only, no user data). See
  `docs/03-implementation/launch-metrics.md`.
- Add anything users must know to `docs/support/known-issues.md`.
