# Release and rollout

## Before the tag

1. Open the release issue (`.github/ISSUE_TEMPLATE/release.yml`) and fill every section with
   linked evidence, except "First week", which stays empty until release day. For an update,
   fill the two "Baseline" boxes (see "Criteria"). Leave a gate unticked if you cannot truthfully tick it.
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
sets `MARKETING_VERSION` (`settings.configs.AppStore` in `project.yml`, 1.0.0 today). Debug,
Release and from-source builds stay unlocked.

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
   condition on app and widget, matching version and build and a clean commit stamp,
   StoreKit linked, Apple Distribution signature, HealthKit with background delivery and the
   App Group. A failure stops the upload. Paste its last line into the release issue.
4. Machine setup it needs (not in the repo): an App Store Connect API key in
   `~/.appstoreconnect/private_keys/`, `~/.appstoreconnect/ohe-release.env` with
   `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_PATH` and `DEVELOPMENT_TEAM`, and two App Store
   provisioning profiles named `<bundle id> AppStore` for the app and the widget. Signing is
   manual because automatic signing needs a registered device for its development profile.

## Release and the first week

**Levers.** Apple never returns users to an older build, so every lever holds the version back or
moves users forward ([design background](../02-design/09-build-and-release.md#staged-rollout-and-rollback-when-you-cannot-roll-back)):

- **Pause the phased release**, if this version has one. It only holds back automatic updates:
  new downloads and manual updates still get the version. A first version can't have one
  (D-34); from 1.0.1, turn it on for automatic updates when you submit, except for an
  expedited fix (below).
- **Remove from sale** (App Store Connect, Pricing and Availability). Stops new purchases
  only: installed copies keep working, and people who downloaded it before can still reinstall
  it. Put the app back on sale when the fix is live.
  Also expire the affected build in TestFlight (which disables its public link), or testers
  can still install it.
- **Ship a fix** with an expedited review (below). There is no other way to change what an
  installed app does.

**First version only (D-34):** choose "Manually release this version" when you submit, and
press Release only after the cooling-off. Keep week 1 quiet: no launch posts or press until the
day-7 check passes (the #107 launch plan starts in week 2).

**Criteria.** Counts, because at 1.0 volume Organizer percentages mean nothing (one crash in 40
sessions is 97.5 % crash-free). A *report* is anything from any channel: Organizer crashes,
TestFlight feedback, the support mailbox, GitHub issues or App Store reviews. Fixed in advance:
don't change them after release day.

Remove from sale (and pause the phased release, if there is one) and ship a fix if any of these
is true:

- Any credible report of data loss, duplicated or wrong exported data, or data sent to a
  destination the user did not choose. One is enough. Credible means a reproduction, a ledger
  or History screenshot, or a receiver-side record.
- A launch crash: the app crashes before its first screen on two or more devices, or once on a
  device you can reproduce it on.
- A vulnerability that is exploited or likely to be (`CYBERSECURITY.md`: contain first). Any
  other vulnerability follows `incident.md` without stopping installs.

Ship a fix, staying on sale (pause the phased release, if there is one), if any of these is
true:

- The same crash signature from two or more devices, outside launch.
- Three or more reports of the same failure from different people in one week, such as exports
  that never run in the background.
- An iOS update breaks HealthKit access or background delivery. If no app-side fix exists,
  publish the workaround in `docs/support/known-issues.md` instead (`incident.md`).

From 1.0.1, also pause the phased release and
ship a fix if, against the previous release:

- Crash-free sessions in Organizer are 0.5 percentage points worse.
- Background terminations (Organizer, or MetricKit's `cumulativeMemoryResourceLimitExitCount`
  and `cumulativeSuspendedWithLockedFileExitCount`) are twice as many per day.

**Cadence:** for the first 7 days, check every criterion every day (the weekly count is a
rolling 7 days). Write one line per check in the release issue's "First week" box:
the date, the counts (zeros too), the crash-free and background-termination figures (recorded
for 1.0 too, though they only become criteria from 1.0.1), and the date the Organizer
figures cover (they lag a day or two). Decide within 24 hours of a criterion being met: act,
or write why it was a false alarm.
Before each later release, write the current version's crash-free and background-termination
figures for its latest 7 days in the new release issue's two "Baseline" boxes: the checks above
compare against them. Without a baseline, don't release the update.

### Expedited review

For a fix to a criterion above, never a feature. Apple decides each request and can refuse;
asking for routine releases makes the next one harder to justify.

1. Raise `settings.configs.AppStore.MARKETING_VERSION` in `project.yml` (1.0.0 to 1.0.1):
   App Store Connect takes no new build for a version that has already shipped. Create that
   version in App Store Connect. Open a new release issue for that version and work through
   "Before the tag" (the affected version's issue stays as its record). Choose the criterion in
   its "Expedited fix" list; that waives the baseline, which a fix days after a release can't
   have yet, then build the fix from
   a new commit on `main` (see "Archive and upload"). The cooling-off may shrink to the time it
   takes to re-read the diff.
2. Submit it for review, choosing manual release again and with phased release off, so the
   fix is available to every user at once. Installed copies stay on the affected version until
   people update, so keep the known-issues entry and notices up. Leave the affected version's phased release paused. When
   Apple approves the fix, press Release that day: an approved fix does nothing until you do.
   If the fix itself ends up in a phased release, choose "Release to All Users" on the fix
   only.
3. Ask at <https://developer.apple.com/contact/app-store/?topic=expedite>: what breaks for users,
   which versions, and what the build changes, in a few lines, with no Health values.
4. Write the request date and Apple's reply in the release issue. If Apple refuses, the fix
   waits for normal review, and the app stays off sale meanwhile if it was removed.

## After the first week

- Day 7 and day 30: write the launch note `docs/03-implementation/launch-metrics.md` asks for
  in the release issue (counts only, no user data). See
  `docs/03-implementation/launch-metrics.md`.
- Add anything users must know to `docs/support/known-issues.md`.
