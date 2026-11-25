# Setup study: TandemDock / Vorssaint first-run and permissions, and Boop's setup

Study date 2026-10-12. Sources read (read-only): `~/NotchHub/app/boringNotch/components/Onboarding/*`, `boringNotchApp.swift`,
`Packages/ScreenCapturePermissionKit`, `Packages/RecorderPortKit/.../Core/Permissions.swift`, `Packages/MenuBarMirrorKit/.../PermissionsChecker.swift`,
`Packages/NotchTabsKit/.../SetupCatalog.swift`, `BoringNotchXPCHelper`, `XPCHelperClient`, `TandemDockServices`, Sparkle wiring,
`docs/screenshot-permission-fix.md`, and Vorssaint's `Core/Permissions.swift` + `UI/Onboarding/OnboardingView.swift` (in `~/NotchHub/research`).
Neither installed app was launched or modified.

## 1. Licensing

* TandemDock is a boringNotch fork: **GPL-3.0** (`~/NotchHub/app/LICENSE`). Vorssaint Utils is **GPL-3.0-or-later** (SPDX headers in its sources;
  `SetupCatalog.swift` and the Recorder `Permissions.swift` in NotchHub are themselves adapted from it).
* Boop is a separate product. Nothing was copied. Everything in `SetupFlow*.swift` is written fresh from the ideas below. Only these
  facts are used, and they are not copyrightable: public Apple API names (`AXIsProcessTrusted`, `CGPreflightScreenCaptureAccess`,
  `AEDeterminePermissionToAutomateTarget`, `SMAppService`, ...) and the `x-apple.systempreferences:` URL strings, which are an Apple interface.
* Re-implementable from ideas only (do not paste): the step ordering, the state machine for Screen Recording, the non-prompting full-disk probe,
  active-only polling, resume-by-persisted-step. Do not lift the SwiftUI views, the string copy, or the SetupCatalog tool descriptions.

## 2. TandemDock onboarding: exact step order

Window: a separate 460x640 `NSWindow` (titled, transparent titlebar, `fullSizeContentView`, centered) hosting `OnboardingView`; opened from
`applicationDidFinishLaunching` when `BoringViewCoordinator.firstLaunch` (an `@AppStorage("firstLaunch")` bool, default true) is set.
One step is shown at a time with a 0.6 s opacity cross-fade. Steps (`enum OnboardingStep`):

1. `welcome`: logo, "Welcome", a sparkle emitter, one "Get started" button. A welcome sound also plays at launch.
2. `chooseTools`: pick a preset (Essentials / Everything / Just the notch) or individual tools from `SetupCatalog`. `SetupApplier.apply(plan)` writes
   feature switches immediately. The chosen tools decide which permission steps appear (`SetupPlan.permissions`).
3. `cameraPermission` (only if a chosen tool needs it).
4. `calendarPermission`.
5. `remindersPermission`.
6. `accessibilityPermission`.
7. `musicPermission` (media controller choice). Sets `firstLaunch = false` here.
8. `finished`: "You're All Set", buttons "Customize in Settings" and "Finish".

Step order is a static array; `nextStep(after:)` takes the first later step the plan needs. Each permission step is one reusable
`PermissionRequestView`: SF Symbol, title, description, a lock-shield "privacy note", and two buttons, "Not Now" and "Allow Access".
Pressing Allow awaits the request, then advances regardless of the answer (no live status is shown in the step). Setup can be reopened at
the tool chooser via `showSetup()`. A second trigger reopens the music step if the NowPlaying API is deprecated.

Not in onboarding: screen recording, microphone, Bluetooth, audio capture, notifications, full disk, automation. These are requested lazily
by the feature that needs them (the SetupCatalog lists them as `needs:` so the chooser can warn). The Sparkle updater is not part of
onboarding either.

Vorssaint (the original of this idea) has 4 steps: `welcome` (language), `purpose` (feature presets), `permissions` (only Accessibility and
Screen Recording, shown as a live list for the selected features), `done`.

## 3. Permissions requested, and how each is requested

| Permission | Where | Request | Status read (live) |
| --- | --- | --- | --- |
| Camera | onboarding step | `AVCaptureDevice.requestAccess(for: .video)` | `AVCaptureDevice.authorizationStatus` |
| Calendar, Reminders | onboarding steps | `requestAccess(to:)` on its CalendarService (EventKit full access) | EventKit status |
| Accessibility | onboarding step, and Recorder/MenuBar shims | via the **XPC helper**: `AXIsProcessTrustedWithOptions(prompt)`; shims also open `Privacy_Accessibility` | `AXIsProcessTrusted()`; the XPC client polls the helper every 3 s and posts `accessibilityAuthorizationChanged` only on change |
| Screen Recording | not in onboarding; lazily by capture features | **one** system prompt per launch, then a real capture probe; Settings opens only from a button | `CGPreflightScreenCaptureAccess` plus signature history (see section 5) |
| Microphone | lazily (mic test, recorder) | `AVCaptureDevice.requestAccess(.audio)` | `authorizationStatus(.audio)` |
| Audio capture | lazily (mixer) | system prompt on first tap | pane `Privacy_AudioCapture` |
| Bluetooth | lazily | system prompt | n/a |
| Automation (Apple Events) | lazily (Music control) | `NSAppleEventsUsageDescription`, temporary-exception entitlements | Vorssaint: `AEDeterminePermissionToAutomateTarget(..., askUserIfNeeded: false)` for Finder and Terminal |
| Full Disk Access | Vorssaint only | no API; opens `Privacy_AllFiles` | Vorssaint probes: read one byte of `TCC.db`, else list protected dirs (`Library/Safari`, `Mail`, `Messages`, `Cookies`, ...) |
| Notifications | Vorssaint only | `UNUserNotificationCenter` | `getNotificationSettings` |
| Login item | none found in TandemDock onboarding | | |

TandemDock is non-sandboxed in practice but its entitlements file carries sandbox keys plus `automation.apple-events`, `device.camera`,
`device.audio-input`, `personal-information.calendars`. Info.plist carries the usage strings: Microphone, Camera, Calendars (full), Reminders
(full), Bluetooth, AudioCapture, AppleEvents. The Accessibility call lives in a separate **XPC helper** (`BoringNotchXPCHelper`, protocol:
`isAccessibilityAuthorized`, `ensureAccessibilityAuthorization(promptIfNeeded)`, plus brightness calls) so the privileged API surface and its
TCC identity sit in a small bundle.

## 4. Live status, deep links

* **Live status.** Two layers. (a) `Permissions` (Recorder shim, copied from Vorssaint) is an `ObservableObject` with `@Published` bools,
  `refresh()` on init and on every `NSApplication.didBecomeActiveNotification` (the user comes back from System Settings, so the status flips
  without polling). (b) Vorssaint adds a **demand-driven poll**: a timer runs only while a permission UI is visible, interval from the
  demand, tolerance 40 percent; UI surfaces register a UUID so a repeated SwiftUI appear cannot leave an unbalanced timer. Accessibility is
  also watched by the XPC client at 3 s.
* **Deep links.** `x-apple.systempreferences:com.apple.preference.security?Privacy_<Pane>` for: Accessibility, ScreenCapture, Microphone,
  Camera, Calendars, AllFiles, FilesAndFolders, Automation, AudioCapture. Notifications use
  `x-apple.systempreferences:com.apple.Notifications-Settings.extension`; App Management uses the newer
  `...com.apple.settings.PrivacySecurity.extension?Privacy_AppBundles`. Fallback is the bare security pane.
* **Opening rule (the lesson of `screenshot-permission-fix.md`).** Before the fix, five copies of the permission logic each called
  `CGRequestScreenCaptureAccess` and opened Settings on every capture failure, so a hotkey re-opened Settings forever. Now: one owner
  (`ScreenCapturePermission`), `refresh()` is a cheap side-effect-free read, `requestFromUserAction()` may prompt or probe at most once per
  launch, `reportCaptureDenied()` never prompts, and `openSettings()` is wired to buttons only.

## 5. The Screen Recording relaunch / stale-grant problem

Two separate effects:

1. **macOS applies a fresh grant to a new process.** After the user toggles the switch, the running process often still gets `false` from
   `CGPreflightScreenCaptureAccess`; macOS offers "Quit & Reopen". Vorssaint handles this by **persisting the onboarding step index
   (`@AppStorage(onboardingStep)`)** so the relaunched app resumes on the same step ("macOS relaunches the app when Screen Recording is granted
   mid-onboarding"). TandemDock relies on its `ApplicationRelauncher.restart()` (open a new instance of the same bundle id with
   `createsNewApplicationInstance`, then `terminate`) behind a menu item.
2. **Ad-hoc signing orphans the grant.** TandemDock is ad-hoc signed (`Signature=adhoc`, no team id), so the TCC entry is keyed to the
   cdhash. Each rebuild is a new app: Settings shows the toggle on, preflight says false. `ScreenCapturePermission` models this as
   `granted / notDetermined / denied / grantedButStale`: it stores the cdhash seen when capture last worked; false now plus a different stored
   cdhash means stale, same cdhash means revoked, nothing stored means never asked (or `promptedBefore` means denied). Stale shows exact
   steps (remove with minus, re-add with plus, relaunch). A real `SCScreenshotManager` capture is the ground truth, cached for the launch;
   blank or failed output is "inconclusive", never "denied".

Boop is also ad-hoc signed (`build_app.sh`: `codesign --sign -`), so both effects apply to it.

## 6. Persistence of progress

* TandemDock: `firstLaunch` bool only (set false at the music step). No resume of an interrupted onboarding beyond that; the music step has a
  separate re-trigger. `SetupPlan` (the chosen tools) is held in `@State`, so a resumed setup asks for everything.
* Vorssaint: `onboardingStep` integer plus `hasOnboarded`; the selection is considered applied once step >= 2, which is what makes a
  mid-flow relaunch resume cleanly.
* Permission state itself is never persisted by them (always read live), except the Screen Recording cdhash history.

## 7. Login item, updater, other infrastructure

* Login item: not part of TandemDock onboarding (no `SMAppService` use found in its onboarding or app file). Boop already has `LoginItem.swift`
  (`SMAppService.mainApp`).
* Sparkle: `SPUStandardUpdaterController(startingUpdater: UpdateConfiguration.isConfigured, ...)`. It starts only when the build has its own
  feed URL and signing key (`SUFeedURL`, `SUPublicEDKey` are empty in the installed build), so an unconfigured build never checks. A "Check
  for updates" menu item exists. Idea for Boop: same guard, do not start an updater without a feed and key.
* Window pattern: onboarding is its own window, not part of the menu bar popover, `isRestorable = false`, closes itself on Finish.

## 8. UI patterns worth keeping (as ideas)

* One step per screen, one clear primary button, "Not now" always available for optional permissions.
* Each permission screen: icon, plain-language "why", one privacy sentence.
* Status refreshed on app activation, so returning from System Settings updates the screen without a click.
* Tool chooser up front so only needed permissions are asked (Boop replaces this with a fixed short list, section 10).
* Weak spots to avoid: Allow always advances even if refused; no live granted/denied status in the step; no model-download progress; Screen
  Recording is handled elsewhere (Boop needs it inside the flow); no final "does it work" test.

## 9. What Boop needs (now and for the personal-agent connectors)

| Item | Why | Required | Request | Status read (never prompts) | Pane |
| --- | --- | --- | --- | --- | --- |
| DeepSeek API key | the lead agent's brain | yes | paste into a secure field, Keychain | Keychain attributes query | none |
| Microphone | wake phrase, commands | yes | `AVCaptureDevice.requestAccess(.audio)` | `authorizationStatus` | `Privacy_Microphone` |
| Accessibility | global hotkeys, typing/clicking in other apps | no | `AXIsProcessTrustedWithOptions(prompt)` then pane | `AXIsProcessTrusted` | `Privacy_Accessibility` |
| Screen Recording | `screen_text`, vision | no | `CGRequestScreenCaptureAccess` once, then pane | preflight + cdhash history | `Privacy_ScreenCapture` |
| Contacts | "call/message Mom" | no | `CNContactStore.requestAccess` | `authorizationStatus(.contacts)` | `Privacy_Contacts` |
| Calendar | "what is on today" | no | `EKEventStore.requestFullAccessToEvents` | EventKit status | `Privacy_Calendars` |
| Reminders | add/read reminders | no | `requestFullAccessToReminders` | EventKit status | `Privacy_Reminders` |
| Automation, per app (Messages, Mail, Notes, Calendar, Finder, Safari) | send messages, drafts, notes | no | `AEDeterminePermissionToAutomateTarget(ask: true)`, target must be running | same call with ask false | `Privacy_Automation` |
| Full Disk Access | local index of files, Messages, Safari data | no | none (pane only) | listing a protected directory | `Privacy_AllFiles` |
| Files and Folders (Desktop, Documents, Downloads) | narrower alternative to FDA | no | asked by macOS on first access (cannot be pre-checked without triggering it) | n/a | `Privacy_FilesAndFolders` |
| Notifications | background-task alerts | no | `UNUserNotificationCenter.requestAuthorization` (bundle only) | `getNotificationSettings` | `Notifications-Settings.extension` |
| Open at login | wake phrase always on | no | `SMAppService.mainApp.register()` | `.status` | `LoginItems-Settings.extension` |
| Speech models | wake, VAD, ASR, speaker check | yes | download via `fromPretrained` at boot | stage callbacks from `wake.load` | none |

Info.plist usage strings added to `build_app.sh`: Contacts, Calendars (full), Reminders (full), AppleEvents, Desktop/Documents/Downloads folders.
Without them macOS silently denies or the process is killed on request.

## 10. Boop's first run (flag `TANDEM_SETUP=1`, default off)

One 460x600 floating glass window. Eleven steps (the speech-model chooser is step 4, section 12), order chosen on purpose:

1. Welcome (3 s). Pressing Start does nothing but advance; the speech model load begins as soon as the boot sequence is allowed to (after step 3).
2. DeepSeek key (10 s, required): secure field, format check, Keychain save, optional liveness check against DeepSeek on Save only.
3. Microphone (5 s, required): system prompt in place, deep link when denied.
4. Accessibility (12 s, optional).
5. Your people and plans: Contacts, Calendar, Reminders as three rows with their own Allow buttons (12 s, optional).
6. Apps it can drive: Automation rows per app (skip by default; the apps must be open to grant).
7. Your files: Full Disk Access deep link, live probe (skip by default).
8. Finishing touches: Notifications, Open at login (8 s, optional).
9. Screen Recording (15 s, optional) **last of the permissions**, because granting it may force a relaunch; progress is persisted so Boop resumes here.
10. Say "Hey ..." test (8 s): confirms the wake model hears the user, then Finish.

Each step shows: what it turns on (bullets), one privacy line, a live status dot, one primary button (Allow, or Open System Settings once
denied), and Skip for optional ones. A satisfied step advances by itself after 0.7 s, so a re-run with most grants present takes seconds. A thin
bar under the card shows speech-model loading (stage based, real stage names; the library does not report byte counts). Time budget: the sum of
the per-step estimates is 85 s with nothing skipped and less with skips (checked in the selftest).

Status checks: all reads are non-prompting and refresh once a second while the window is open plus on app activation (the user returning from
Settings). Apple Events and Full Disk probes run only while their own step shows. Screen Recording uses the stale-grant state machine; if the user
opened the pane and returns still not granted, a "Restart Boop" button appears (relaunches the bundle, setup resumes on the same step).

Persistence: `tandem.setup.progress` JSON in UserDefaults (current step, skipped steps, started time, completed flag). Finish later (the x) keeps
it. Delete the key to rerun: `defaults delete com.abhay.tandem tandem.setup.progress`.

Enable: `TANDEM_SETUP=1` env, or `defaults write com.abhay.tandem TANDEM_SETUP -bool true` (the defaults route survives a relaunch).
`TANDEM_SETUP_FORCE=1` shows it even after completion.

## 11. Implementation map (`TandemApp/Sources/Tandem`)

* `SetupFlowPermissions.swift`: `PermissionKind`, `PermState`, `SetupPane` deep links, `PermissionSystem` (reads) and `PermissionRequester`
  (prompts) protocols with live implementations, `PermissionsChecker`, `SetupKeychain`, `DeepSeekKey`.
* `SetupFlowModel.swift`: step catalogue and copy, `SetupProgress`, `SetupModelStatus`, `SetupFlowModel`.
* `SetupFlowView.swift`: the SwiftUI window content (Theme tokens, `tandemGlass`).
* `SetupFlowWindow.swift`: `SetupFlow` launcher and relaunch, fakes, `--setup-demo` screenshots of our own window.
* `SetupFlowChecks.swift`: `Tandem --selftest setup`.
* Hooks (one-liners): `AppController.swift` (start, skip launch-time screen prompt while active, gate boot on the mic step, forward model
  stage messages, post the wake notification), `SelfTest.swift` (dispatch), `main.swift` (`--setup-demo`), `build_app.sh` (usage strings).

Left for the user to decide: wire the Keychain key into `tools/lead.sh` (it reads `DEEPSEEK_API_KEY` from a project `.env` today;
`security find-generic-password -s com.abhay.tandem -a deepseek-api-key -w` would read the stored one).

## 12. Hardware-aware model chooser (step "Speech models")

**Flow.** After the microphone step the window profiles the machine (`MacHardwareDetector`: chip, total/performance cores, RAM, Metal GPU name and
working-set size, Neural Engine, free disk, battery or plugged in, OS, backends metal/coreml/cpu), reads `TandemApp/model_catalog.json`, and shows
the recommended pack with its download size, a one-line effect on quality, speed and privacy, the other real packs, and an "individual models"
list (licence, voices, size per model). Nothing downloads until the user presses the button labelled with the size ("Download 1.1 GB").
`ModelConsent.grant` is only called from that button; `ModelInstaller.install` throws `noConsent` without a token that covers the pending bytes.

**Default.** The smallest pack that gives the complete local experience for the machine class, never the biggest download. Apple Silicon with 24 GB or
more gets Standard first and Full offered as an upgrade with its extra size; 16 GB gets Standard; packs that do not fit free disk (size x 1.1 + 1 GB)
are skipped; a machine with no comfortable pack gets the lightest real one, flagged "tight".

**Tiers (data, in the catalog).** `requires` is a list of alternatives, any one of which qualifies: Full = Apple Silicon 24 GB, or 16 GB RAM with a CUDA
GPU of 8 GB+; Standard = Apple Silicon 16 GB, or 12 GB RAM with 4 GB GPU memory; Lite = 8 GB RAM, CPU only; Cloud voice = anything. A Windows build only
adds a `HardwareDetector` and models whose `platforms` include `windows` (backends cuda/directml/onnx are already in the schema).

**Catalog schema** (`model_catalog.json`, schema 1): per model `id, name, role (wake|vad|speaker|asr|tts|tts-streaming|decider|cloud), repo, revision,
license, size_mb, sha256, verify (hf-lfs|sha256|none), backend[], platforms[], min{ram_gb, apple_silicon, gpu_vram_gb, backend_any[]}, ram_gb, dest
(swift|hf|none), check, voices[], available, requires[], optional`; per pack `id, name, tier, summary, models[], requires[], changes{quality, speed,
privacy}`. Real entries come from `~/boop/models.toml` (kws, vad, voiceprint, Qwen3-ASR 0.6B, Kokoro, Kyutai TTS and voices, two optional Qwen TTS).
Moonshine tiny, Piper, both deciders and cloud speech are listed as `available: false` with no size: the Lite and Cloud-voice packs show "not available
yet" and cannot be downloaded until those entries get a repo, revision, size and licence. Catalog lookup order: app bundle resource, `TANDEM_MODEL_CATALOG`,
`~/Library/Application Support/Tandem/model_catalog.json` (user override), then the source tree.

**Download.** `ModelInstaller`: disk check first, then per file (Hugging Face tree listing at the pinned revision) `.part` file with HTTP Range resume, size
check, sha256 check against the LFS oid Hugging Face publishes (catalog `sha256` is null: no hash was invented), one automatic re-download on a mismatch,
rename, marker-file check, then a record in `models_installed.json`. Models already on disk (marker file present) count as installed. `swift` models land in
the speech-swift cache folder, others in Application Support/Tandem/models.

**Benchmark and fallback.** `ModelChooser.runBenchmark()` (AppController calls `SetupFlow.modelsLoaded()` after `wake.load`) times ASR on a short clip and TTS
on a sentence within an 8 s budget through `SetupBenchHooks`. Real-time factor above 0.8 (work seconds per media second) falls back one tier
(Full to Standard, then Cloud voice when it exists) and records why; not measured means keep. Re-run any time from the menu item "Model packs..." (only
shown with TANDEM_SETUP on), which re-profiles and reopens the step so packs or single models can be swapped.

**Files:** `SetupHardware.swift`, `SetupModels.swift`, `SetupModelInstaller.swift`, `SetupModelChooser.swift`, `TandemApp/model_catalog.json`
(copied into the app bundle by `build_app.sh`). Hooks added: boot waits for the chosen pack to be installed, `modelsLoaded()` after load, a menu item.
