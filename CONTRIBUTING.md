# Contributing

This owner-directed project does not recruit maintainers or solicit roadmap
work. The owner may choose to review a narrowly scoped external patch, but
submitting one does not create an expectation of review, support, or a project
role.

Inbound licence equals outbound: FSL-1.1-ALv2 (`LICENSE`), or Apache-2.0 for the reference receiver.
The app icon (`Apps/Icon/`) is all rights reserved, so changes to it are not accepted from outside
contributors; open an issue instead (`TRADEMARKS.md`).

## Developer Certificate of Origin

Every commit must be signed off (`git commit -s`) under DCO 1.1:

```
Developer Certificate of Origin
Version 1.1

Copyright (C) 2004, 2006 The Linux Foundation and its contributors.

Everyone is permitted to copy and distribute verbatim copies of this
license document, but changing it is not allowed.

Developer's Certificate of Origin 1.1

By making a contribution to this project, I certify that:

(a) The contribution was created in whole or in part by me and I
    have the right to submit it under the open source license
    indicated in the file; or

(b) The contribution is based upon previous work that, to the best
    of my knowledge, is covered under an appropriate open source
    license and I have the right under that license to submit that
    work with modifications, whether created in whole or in part
    by me, under the same open source license (unless I am
    permitted to submit under a different license), as indicated
    in the file; or

(c) The contribution was provided directly to me by some other
    person who certified (a), (b) or (c) and I have not modified
    it.

(d) I understand and agree that this project and the contribution
    are public and that a record of the contribution (including all
    personal information I submit with it, including my sign-off) is
    maintained indefinitely and may be redistributed consistent with
    this project or the open source license(s) involved.
```

Signing off licenses the contribution under the licence of the files it changes:
FSL-1.1-ALv2 (`LICENSE`) for the app and libraries, Apache-2.0 for the reference receiver.
`Apps/Icon/` takes no outside contributions.

Copy-paste:

```
git commit -s
```

## Review

If the owner has agreed to review a patch, open a pull request against `main`.
Review is best-effort. The PR template is the checklist. Licence and ownership
rules are in `GOVERNANCE.md`.

The **public API** for versioning is the export wire (`spec/`, `ohe.wire/1`) and the
documented HTTPS/MQTT contracts. Removing a schema field is a major bump even if no
Swift symbol changed. App UI is not that API.

## Required checks and emergency bypass

`main` is protected by the `main` ruleset: no force-push or deletion, and a pull request
merges only when its required checks pass. The ruleset is the list of record
(`gh api repos/colinedwardwood/open-health-export/rulesets`); `ios-ui` joins it once it has
been green on three consecutive `main` runs (#201).

Emergency bypass (owner only, for a fix that can't wait for a red check that is not
caused by the fix, such as a runner outage):

1. Open the PR as usual and say in it which check is red, why it is unrelated, and the
   run that shows the same failure on `main`.
2. Merge with the ruleset's owner bypass. Never bypass `gitleaks`, `signed-off-by` or
   `export-core`.
3. The same day, open an issue for the red check, link the bypassed PR, and fix or
   re-run it before the next release build.

## Rules

- No real health data in the repo, issues, or CI, including your own. If that happens, follow
  the incident steps in `SECURITY.md`.
- No new runtime dependency without an ADR and a Linux-build check.
- Changelog fragment in `changes/unreleased/` for user-visible changes. Fragments are
  engineering notes and are not published as-is: at release the owner writes the user-facing
  `CHANGELOG.md` entry and store release notes from them and archives them
  (`docs/runbooks/release-rollout.md`).
- Frozen `spec/` versions are not edited in place.
