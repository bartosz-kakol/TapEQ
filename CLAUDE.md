# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

TapEQ is a macOS menu bar app (Swift, SwiftUI, Core Audio C APIs) that applies parametric EQ to system audio per output device and per app. It uses Core Audio process taps and a private aggregate device: no driver, no HAL plug-in, no device visible to other apps. `README.md` has the design and the Bluetooth latency measurements; read it before changing the engine.

Hard constraints from the project owner: public APIs only, no drivers, no third-party dependencies (tests may use one only if necessary; the one exception, approved by the owner, is Sparkle for updates), no code copied from GPL projects, minimum macOS 14.2, universal binary, hardened runtime, no App Sandbox.

Use the project's terms in code and UI: **Preset**, **Rule**, **Override**, **Effective preset**.

## Commands

```sh
# Build (Debug)
xcodebuild build -scheme TapEQ -destination 'platform=macOS' -derivedDataPath build/dd

# Build (Release, universal)
xcodebuild build -scheme TapEQ -configuration Release -destination 'generic/platform=macOS' -derivedDataPath build/dd

# All tests
xcodebuild test -scheme TapEQ -destination 'platform=macOS' -derivedDataPath build/dd

# One test class or one test
xcodebuild test -scheme TapEQ -destination 'platform=macOS' -derivedDataPath build/dd \
  -only-testing:TapEQTests/ResolverTests
xcodebuild test -scheme TapEQ -destination 'platform=macOS' -derivedDataPath build/dd \
  -only-testing:TapEQTests/ResolverTests/testStep1BypassBeatsEverything

# Only the lines that matter from a build
... 2>&1 | grep -E "error|warning:|BUILD" | grep -v appintents

# Release tooling ("Updates and releases" below)
scripts/release.sh --help
scripts/release.sh --dmg build/dd/Build/Products/Release/TapEQ.app   # unsigned DMG preview
```

The build must stay free of warnings in project code. The `appintentsmetadataprocessor` warning is Xcode's own and is expected. There is no linter.

`build/` is ignored by git. The first test run in a session can take a few minutes while the host app launches.

## The Xcode project

The project uses Xcode 27's `project.xcproj` format (a JSON-like file), not `project.pbxproj`. There is no XcodeGen `project.yml`; the file is edited by hand and the owner keeps the project open in Xcode, so do not regenerate or replace it.

- Source folders are synchronized: a file added under `TapEQ/` or `TapEQTests/` joins its target automatically. Adding a source file needs no project edit.
- After editing the project file, validate and normalize it with `/Applications/Xcode.app/Contents/Developer/usr/bin/xcprojformatter --update TapEQ.xcodeproj`. It rejects malformed input with a message that names the problem.
- `TapEQ/Info.plist` is a partial plist merged with the generated one (`GENERATE_INFOPLIST_FILE`). It exists because `NSAudioCaptureUsageDescription` and Sparkle's `SU*` keys have no `INFOPLIST_KEY_` build settings. `SUFeedURL` is built from the user-defined setting `APP_GITHUB_REPOSITORY`; it ships in every build, so neither it nor the `master` branch may change after the first release. It is excluded from the target's resources through `membership-exceptions`; a new file that must not be bundled needs the same treatment.
- `SWIFT_INCLUDE_PATHS` points at `TapEQ/DSP/RTAtomics`, a header-only C module (`import RTAtomics`). Both targets need it.
- Tests are hosted by the app (`TEST_HOST`/`BUNDLE_LOADER`) and use `@testable import TapEQ`.
- Swift packages: top-level `packages` (`"kind": "remote"`, `repository`, `version` with `up-to-next-major-version`), and on the target `package-product-members` with `package` set to the package's *name* (`Sparkle`, not the URL) and `"build-phase": { "build-phase": "frameworks" }`. The formatter silently drops keys it does not know, so check the result with a build. `Package.resolved` is under `TapEQ.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/`.

## Swift conventions that are easy to get wrong

- Swift 5 language mode, default isolation is `nonisolated` (the template's `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` was removed on purpose). UI, model, engine and monitor classes are marked `@MainActor` explicitly; DSP and the render path are deliberately not.
- HAL listeners are registered on the main queue and hop with `MainActor.assumeIsolated`. Timers and `asyncAfter` closures do the same.
- Deployment target is 14.2: no `Synchronization.Atomic` (macOS 15), no `AudioHardwareSystem` Swift wrappers (macOS 15), no `CATapDescription.bundleIDs` without an availability check (macOS 26).
- When the app hosts unit tests (`AppEnvironment.isRunningTests`) it must stay inert: no engine start, no activation policy change, and `PersistentStore.standard` resolves to a temporary folder. Keep new launch-time behaviour behind that guard.

## Architecture

```
UI (SwiftUI)  ──reads/edits──▶  AppModel  ──EngineConfiguration──▶  AudioEngine
                                   │                                    │
                              PersistentStore                 ProcessMonitor, DeviceMonitor
                                                                        │
                                                                    TapGraph ──▶ RenderContext / EQKernel (IO thread)
```

**Model (`TapEQ/Model`)**. `AppModel` (`@Observable`) owns presets, rules, known devices, overrides and settings. Every mutation saves (debounced) and calls `pushConfiguration()`, which hands the engine a value snapshot: `ResolutionContext` plus presets. Overrides and the audition are in memory only; the audition is injected as a device override at push time. `Resolver.resolve` is the single, pure implementation of the resolution order (bypass → app override → app-on-device rule → app rule → system sounds left alone → device override → device rule → none); a match whose preset is nil ("None") still wins. Rules that point at a deleted preset are skipped, not removed.

**Engine (`TapEQ/Engine`)**. `AudioEngine.reconcile()` is the one place where state becomes audio. It computes a `GraphPlan` (one `TapPlan` per app-level preset, plus one global tap if the device has a preset) and compares it with what is running:

- equal plan: nothing;
- same shape, different process lists: `TapGraph.updateScope` edits the live tap in place;
- different shape: a second `TapGraph` is built in `.standby` next to the running one and they cross-fade once its taps carry audio;
- no graph yet: built `.audible`;
- capture permission not yet proven: built `.probe` (taps do not mute, nothing is played). There is no public API for the permission, so it counts as granted once a tap delivers a non-zero sample.

A `TapGraph` is immutable in shape: taps + private aggregate device + one IOProc. Teardown order is fixed: stop → destroy IOProc → destroy aggregate → destroy taps.

Processes with an app-level rule are in their tap even while idle, and are excluded from the global tap, so starting playback does not change the plan. A process playing to a non-default device is excluded everywhere.

**Fail open is the governing rule.** `mutedWhenTapped` taps silence their processes while read, so no tap may be left muting without a graph that plays. Any new failure path must destroy taps first and rebuild afterwards (`tearDownAll`). The heartbeat, watchdog, device/format callbacks, sleep notification and audio-server-restart handler all follow this. A standby graph must never outlive the graph it is replacing.

**DSP (`TapEQ/DSP`)**. RBJ biquads, Direct Form II Transposed. Audio is Float32 end to end but coefficients and filter state are `BiquadScalar` (Double): Float coefficients cannot meet the 0.1 dB accuracy requirement for low bands, and a test pins this. Coefficient sets are published through two atomic cells (`pending`, `retired`) and reached by a per-sample ramp.

**UI (`TapEQ/UI`)**. There is no SwiftUI scene: `TapEQApp` is an AppKit `@main` that runs `NSApplication` with `AppDelegate`. The menu bar item is an `NSStatusItem` with a native `NSMenu` (`StatusMenuController`), rebuilt from a `MenuState` value when the menu opens and while it is open; only its header (`StatusMenuHeader`: output, effective preset, the EQ on/off tile) is SwiftUI in an `NSHostingView`. Overrides are set from per-target submenus ("Follow Rules" + presets) and always use `.untilCleared`. The main window is an `NSWindow` hosting `MainWindowView`, owned by `MainWindowController`, because a SwiftUI `Window` scene cannot be kept closed at launch on macOS 14. The app is `LSUIElement`; `AppDelegate` installs a main menu by hand so ⌘Q, ⌘W and text editing shortcuts work.

**Updates (`TapEQ/Updates`)**. `UpdateController` (`@Observable`, owned by `AppDelegate`, passed to the status menu and into the main window's environment) wraps Sparkle's `SPUStandardUpdaterController`. It is started after launch only in Release builds, outside the test host, and once `SUPublicEDKey` holds a real key (32 bytes, base64); otherwise `availability` says why and the update UI hides or explains itself. Scheduled updates use gentle reminders: Sparkle shows its window only when it would be in focus anyway; otherwise `pendingUpdateVersion` turns the menu item into "Update to TapEQ x.y…". Installing quits TapEQ through `NSApp.terminate`, so the taps are torn down in `applicationWillTerminate` like any quit. "Updates and releases" below covers the release side: `scripts/release.sh`, the DMG, notarization, the signed `appcast.xml` at the repository root.

Artwork is the owner's: `TapEQ/AppIcon.icon` (Icon Composer; matched by `ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon`) and the `MenuBarGlyph` template SVG in the asset catalog. `MenuBarIcon` draws the override dot and the bypass slash on top of the glyph in code; do not redraw or restyle the artwork itself.

## Real-time code

`RenderContext.render` and everything in `EQKernel` that it calls run on the device's IO thread. In that code: no allocation, locks, logging, dispatch, class instances, arrays, closures or existentials. State is plain memory allocated up front in `RenderMemory` / `EQKernel.create` and reached through unsafe pointers; cross-thread communication goes through the `tapeq_atomic_*` cells only. Use `while` loops over indices, as the existing code does. Judge real-time behaviour in a Release build.

## Hazards when running against live audio

This app changes what the user hears, and experiments happen on the user's own machine.

- **Never pass a tap `latency-in` more negative than the system's compensation.** A value that is too large crashes `coreaudiod` and interrupts all audio on the Mac. This is why the Bluetooth latency trim (`GraphPlan.latencyTrimFrames`) is opt-in, Bluetooth-only and guarded by a circuit breaker. Do not experiment with other values on the user's machine without asking. During development −60 frames on the built-in speakers, −88 on a DisplayPort monitor and −7,700 on AirPods Max each crashed the audio server; −7,680 (the latency AirPods Max report) is fine. See "Bluetooth latency" in the README.
- Check `/Library/Logs/DiagnosticReports/` for new `coreaudiod-*.ips` files after any engine experiment.
- Stop only the instance you started, by PID. The owner often has their own instance running from Xcode; a `pkill -f TapEQ` kills that too.
- Do not change the system's default output device or reset the app's privacy permission to test something. Ask, or use the hooks below.
- `appcast.xml` at the repository root is live for every installed copy once pushed to `master`, and it is signed: never edit or push it unless a release is being made, and never by hand. Do not run `scripts/release.sh --setup` (it creates a Keychain key and edits `Info.plist`) or a release run without the owner.
- Launch through LaunchServices (`open`), not by running the binary, so the app rather than the terminal owns the audio capture permission.

### Development hooks

```sh
open -n --env TAPEQ_DATA_DIR=/path/to/dir --env TAPEQ_LOG_FILE=/path/to/log \
  build/dd/Build/Products/Debug/TapEQ.app
```

| Variable | Effect |
| --- | --- |
| `TAPEQ_DATA_DIR` | Use this folder instead of `~/Library/Application Support/TapEQ/`. Always set it for experiments, so the user's real rules are untouched. |
| `TAPEQ_LOG_FILE` | Engine log plus one line of levels per second. This is how to verify the engine without the UI. |
| `TAPEQ_TRACE` | Adds a line per tick with each tap's silence counters. |
| `TAPEQ_OUTPUT_DEVICE_UID` | Debug only: treat this device as the output instead of the system default. |
| `TAPEQ_OPEN_SECTION` | Debug only: open the main window on `presets`, `devices`, `apps` or `settings`. |
| `TAPEQ_SNAPSHOT_DIR` | Debug only: render screens to PNG and quit. Offscreen rendering does not draw the sidebar or scroll views; for a faithful picture open a section and use `screencapture -l <window id>`. |

A process without a bundle ID is matched as `exec:<name>` (for example a rule for `exec:afplay`), which makes command-line players usable as test sources without touching the user's own apps.

## Updates and releases

TapEQ updates itself with [Sparkle 2](https://sparkle-project.org), and GitHub is the only host. Tags and GitHub releases are made by hand; `scripts/release.sh` does the rest.

| Piece | Where it lives | Role |
| --- | --- | --- |
| **Sparkle 2** | Swift package, linked by the app | Checks for updates, verifies them, installs them |
| **`appcast.xml`** | Repository root, `master` branch | The list of releases: version, download URL, size, EdDSA signature, release notes. The whole file is signed too |
| **EdDSA key pair** | Private half in the login Keychain; public half in `TapEQ/Info.plist` (`SUPublicEDKey`) | Proves an update came from you |
| **Developer ID + notarization** | Apple | Lets Gatekeeper open the app, and keeps its code identity the same between versions, so the System Audio Recording permission survives an update |
| **DMG** | Attached to a GitHub release | One file, for installing by hand and for Sparkle |
| **`scripts/release.sh`** | This repository | Checks the app, builds, signs and notarizes the DMG, updates the appcast, verifies the upload |

### How an installed copy updates

1. Once a day (`SUScheduledCheckInterval` = 86400) Sparkle downloads `https://raw.githubusercontent.com/bartosz-kakol/TapEQ/master/appcast.xml`. Nothing else is sent: no system profile.
2. It checks the feed's own signature (`SURequireSignedFeed`). If an entry has a higher `sparkle:version` (`CFBundleVersion`) than the running app, there is an update.
3. **Gentle reminder.** TapEQ lives in the menu bar, so Sparkle's window is not thrown in front of the user. Unless TapEQ is in front anyway, the menu bar menu shows **Update to TapEQ x.y…** instead of **Check for Updates…**, and so does Settings › Updates.
4. When the user accepts, Sparkle downloads the DMG from the GitHub release and checks its size and EdDSA signature before opening it (`SUVerifyUpdateBeforeExtraction`), then the Developer ID signature of the app inside. It quits TapEQ (normally, so `applicationWillTerminate` destroys the taps first), replaces it and relaunches it.

The newest entry in the appcast is what everyone gets. **Pushing `appcast.xml` is the moment a release goes live.**

The updater is not started in Debug builds, while the app hosts the unit tests, or while `SUPublicEDKey` is still the placeholder; Settings › Updates says which. `UpdateController` holds all of it.

### One-time setup

```sh
scripts/release.sh --setup
```

It resolves the Swift packages into `build/SourcePackages`, so Sparkle's tools (`generate_keys`, `generate_appcast`, `sign_update`) are always those of the version the app links. Then it checks, and where it can, sets up:

1. **Repository**: `APP_GITHUB_REPOSITORY` in the project (`bartosz-kakol/TapEQ`) and the `master` branch make up `SUFeedURL`. **Neither can change after the first release**: every installed copy has the URL built in.
2. **Signing key**: creates the EdDSA key pair if the Keychain has none, and writes the public half into `TapEQ/Info.plist` if it still holds the placeholder. Commit that. `generate_keys` uses the Keychain account `ed25519` unless `TAPEQ_SPARKLE_ACCOUNT` names another; one key can sign any number of apps.
3. **Back the key up**: `generate_keys --account ed25519 -x <file>`, and keep the file in a password manager. **If this key is lost, installed copies can never be updated again.**
4. **Developer ID certificate**, with its private key in the Keychain. The DMG is signed with it. If Xcode's Direct Distribution signed the app with a cloud-managed certificate, create a local one in Xcode › Settings › Accounts › Manage Certificates.
5. **Notarization credentials**: `xcrun notarytool store-credentials TapEQ --apple-id <Apple ID> --team-id <team ID>` (with an app-specific password), or an App Store Connect API key. Another profile name works with `TAPEQ_NOTARY_PROFILE`.
6. **dmgbuild**: installed at a fixed version into a virtual environment under `build/`.

### Each release

1. **Version.** `scripts/release.sh --bump 1.1` sets `MARKETING_VERSION` (shown to users) and raises `CURRENT_PROJECT_VERSION` by one, past the newest build in `appcast.xml`. Sparkle compares the build number, so it must be a whole number that goes up every release. Commit.
2. **Archive.** In Xcode, **Product › Archive**, then **Distribute App › Direct Distribution**. Wait for notarization, then export `TapEQ.app`.
3. **Notes** (optional). Write the release notes as Markdown, say `notes.md`. Sparkle shows them in its update window.
4. **Build the release:**

   ```sh
   scripts/release.sh ~/Desktop/TapEQ.app notes.md
   ```

   It checks the app: bundle ID, whole-number build, feed URL, universal binary, `codesign --verify --deep --strict`, a `Developer ID Application` authority, the hardened runtime, `stapler validate`, `spctl --assess`. Then the setup: `SUPublicEDKey` equals the Keychain's key (otherwise `generate_appcast` silently leaves the signature out), the build is newer than the newest in `appcast.xml`, `appcast.xml` has no uncommitted changes, the DMG is not on GitHub already, the signing identity and the notary profile work.

   Then it builds `build/release/v<version>/TapEQ-<version>.dmg`, mounts it to check that the app inside still verifies, signs it with the app's Developer ID (`--timestamp`), notarizes it, staples it and checks it with `spctl --type open`. Last, `generate_appcast` adds the entry, signs it and re-signs the feed; the script checks the new entry's URL, length and signature with `sign_update --verify`, then copies `appcast.xml` to the repository root.

   Nothing is published yet. The script prints the next three steps with the exact commands.
5. **Tag and upload.** Tag `v<version>`, push the tag, and create the GitHub release with the DMG attached **under exactly its file name**:

   ```sh
   git tag v1.1 && git push origin v1.1
   gh release create v1.1 build/release/v1.1/TapEQ-1.1.dmg --title "TapEQ 1.1" --notes-file notes.md
   ```

   Never rebuild or re-staple the DMG after this point: the signature in the appcast covers those exact bytes.
6. **Verify.** `scripts/release.sh --verify` downloads the newest entry's file from GitHub and checks its HTTP status, size and EdDSA signature, checks the appcast's own signature, and says whether the live feed already offers it.
7. **Publish.** Commit and push `appcast.xml` to `master`. Run `--verify` again a few minutes later to see it live (raw.githubusercontent.com caches briefly).

**Rollback:** revert the `appcast.xml` commit and push. Copies that already updated stay updated; fix forward with a higher build number.

**Never edit `appcast.xml` by hand.** It is signed, and builds that require a signed feed reject a modified one. To change it, run `generate_appcast` again (or revert).

### The DMG

- `scripts/dmg/dmg_settings.py` is the dmgbuild layout: the app and an `Applications` link, the volume icon from `Contents/Resources/AppIcon.icns`, the background, a 640×392 window with 128 pt icons, format `ULMO` on HFS+. dmgbuild writes the layout into `.DS_Store` directly, so nothing scripts Finder.
- `scripts/dmg/background.tiff` is drawn by `scripts/dmg/draw_background.swift` at 1x and 2x (the 2x PNG says 144 dpi) and combined with `tiffutil -cathidpicheck`. Redraw it with `scripts/release.sh --background`.
- `scripts/release.sh --dmg <TapEQ.app>` builds an unsigned preview into `build/dmg-preview/` and opens it, for working on the layout. Any build works, a local Release build included.

### Measured along the way

- **`window_rect` height includes Finder's title bar** (32 pt on macOS 27): the 640×360 background needs a 640×392 window.
- **Finder icon labels are black in light mode and white in dark mode**, and the background cannot follow the appearance. The band under the icons has a relative luminance between 0.171 and 0.184, which keeps at least 4.4:1 against both; `draw_background.swift` measures this and fails if a change breaks it.
- **`hide_extensions` breaks strict code signature checks.** dmgbuild records it as `com.apple.FinderInfo` on the app bundle, and `codesign --verify --strict` rejects that in the image and in every copy dragged out of it. Finder hides `.app` by default, so the layout does without it.
- **`generate_appcast` silently skips the EdDSA signature** when the app's `SUPublicEDKey` does not match the signing key. The script checks the key first and the new entry after.
- `generate_appcast` keeps existing entries and their own URLs when the old `appcast.xml` is in its folder. It works in a folder holding only the new DMG, so it makes no delta updates and leaves older entries alone. It keeps the newest 3 entries.
- `generate_appcast` refuses archives whose app signature does not verify.
- `notarytool submit --wait` can exit non-zero or print nothing (no network). The script reads the JSON status and prints `notarytool log <id>` on failure.
- Under `set -o pipefail`, `cmd | grep -q` can fail because `grep -q` exits early and `cmd` gets SIGPIPE. The script captures output first, then tests it.
- From macOS 27 on, `hdiutil attach` is deprecated in favour of `diskutil image attach`; `diskutil image` has no `detach`, so `diskutil eject` unmounts.
- Privacy grants such as System Audio Recording are tied to the code signature. Developer ID builds keep them across updates; ad-hoc or differently signed builds lose them.
- With App Sandbox Sparkle would need extra XPC setup. TapEQ has no sandbox.

## Status

Commit only when asked, and never add a Co-Authored-By line (or any other line crediting Claude) to a commit message. Several acceptance checks need a person at the machine. "Measured" below means checked through the engine's level meters and logs on real audio, not by ear.

| Check | State |
| --- | --- |
| An app rule changes only that app's sound; no device appears in Control Center or Audio MIDI Setup | Measured with stand-in sources (`exec:afplay`); output level matched the preset. Not checked by ear, with Spotify/Safari, or in Control Center. |
| A device rule follows output switches with no manual action | Not run (needs switching the Mac's output). |
| App rule beats device rule; app override beats both; "Bypass all" removes every tap | Rule vs. rule and bypass measured. App override: unit tests only. |
| Opening a mic on AirPods (profile switch) recovers audio within about 1 s | Not run. |
| Force-quitting restores normal audio | Partly: after `kill -9` the system had destroyed the old tap. Not checked by ear. |
| Denying the capture permission leaves audio untouched and shows a message | Not run (permission already granted on the build machine). |
| Duplex outputs (USB headsets): taps map to the last input buffers | Confirmed on a virtual duplex device (layout `[1, 2]`), not on real hardware. |
| With "Equalize system sound effects" off, an alert sound is not tapped and does not cause a graph to be built | Unit tests on the resolution order only. `systemsoundserverd` was observed as the process that plays the alert sound; the engine was not run against it. |
