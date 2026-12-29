<!--
SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
SPDX-License-Identifier: FSL-1.1-ALv2
-->

# App Store screenshots (6.9" iPhone)

The app is iPhone-only, so this one set covers every iPhone size. Each frame is a real
screen rendered by a UI test, with synthetic data and the app unlocked. No real health
data is used.

| # | File | UI test | Caption |
|---|------|---------|---------|
| 1 | `01-run-summary.png` | `testStoreScreenshot1RunSummary` | Never calls a failure a success |
| 2 | `02-export-overdue.png` | `testStoreScreenshot2ExportOverdue` | Know when exports go quiet |
| 3 | `03-home-assistant.png` | `testStoreScreenshot3HomeAssistantSensors` | Sensors that set themselves up |
| 4 | `04-destinations.png` | `testStoreScreenshot4Destinations` | Your server, your broker, your folder |
| 5 | `05-no-account.png` | `testStoreScreenshot5NoAccount` | No account. No analytics. |

What each frame shows:
1. A delivered run's detail in History: what was sent, where, and how long it took.
2. Status with a Home Assistant destination whose last delivery was 8 days ago.
3. MQTT setup listing the sensors Home Assistant creates through discovery.
4. The destination choices: Home Assistant, MQTT, your own HTTPS server, a Files folder.
5. First run's welcome: no account, no cloud of ours.

The script writes the plain screens, which can be uploaded as they are. The captions
aren't in the images: App Store Connect has no caption field, so to use them, set
each one over its frame in a design tool before upload (owner's step, not automated).

Captions are 6 words or fewer. They name no price, competitor, other platform or Apple
framework, and no frame shows an Activity-ring look-alike. Frames 2 to 4 show the app's
own screens, which name Home Assistant as a destination, as the store description does;
MKT-02 bars other platforms' names from metadata, screenshots included, so these
three frames can't ship until the owner either revises MKT-02 for naming a destination
the app works with, or picks frames that don't show it.

## Capture

On a Mac with Xcode and xcodegen, from the repo root:

```sh
scripts/store-screenshots.sh
```

This takes about 10 minutes the first time and about 5 after. The first run creates
a 6.9" simulator ("iPhone 17 Pro Max"). Each run sets the status bar to 9:41 with
full signal and battery, builds once, installs the app fresh before each of the five
tests so a frame shows only its own fixtures, and writes `01-run-summary.png` to
`05-no-account.png` in `build/store-screenshots/`, next to the `.xcresult` bundle
they came from. Pass another model or folder as arguments:
`scripts/store-screenshots.sh "iPhone 16 Pro Max" ~/Desktop/shots`.

On every other run, CI included, these tests return at once without capturing:
they capture only when the script sets `OHE_UI_STORE_SCREENSHOTS`.

Before upload, the owner checks each frame and records the sign-off (#92): 2.3.3 (the
real app), 2.3.8 (fit for all ages), 2.3.9 (only synthetic data) and 5.2.5 (no Apple
look-alikes).
