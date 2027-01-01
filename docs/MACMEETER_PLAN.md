# MacMeeter plan

**Status, 31 December 2026:** all six sections are built and tested on simulated devices. The engine has also run for an hour each on real devices with captured apps and with a real input. The driver is installed on one Mac and works there. Releases are unsigned. What remains needs everyday use, other Macs or a paid Apple Developer account, and is listed under each section.

The order changed. The plan began with a live two-app test, but the Mac's audio was in use, so the engine was chosen by design and tested on simulated clocks first. [How the engine works](ENGINE.md) records the reasoning. The live test can still overturn it.

## Rules the code must keep

- **Strips draw from snapshots and act on the live mix.** Rows and outputs skip redraws by comparing the values in [MixerState.swift](../Sources/MacMeeter/MixerState.swift). Anything new a strip shows must be added there, or it can go stale. Actions go through `LiveMix`, never through a snapshot. AppKit draws the meters and level sliders, outside SwiftUI.
- **Every edit reaches the saver and the engine as it happens.** Change profiles only through `MixerModel.profiles`, and levels through it or `setLevel`, which skips redrawing the window. An earlier version saved from `onChange` and could lose the last edit on quit. `ProfileSaver` writes 400 ms after edits pause, at least every 2 seconds, and on quit, deactivation or window close.
- **Status is not an edit.** What the engine reports goes in `Session`, which is never saved.
- **Device loading at launch stays synchronous.** An asynchronous version hid a one-off 67 ms read, but briefly showed a blank window and could miss a device change.
- **Dragging a slider stays fast.** On an M2 Max, `scripts/benchmark.sh` measures 0.12 ms a step with 5 sources and 0.16 ms with 21. When SwiftUI drew the sliders it was 4.1 and 11.8 ms.
- **Nothing on an audio thread allocates, locks, logs or waits.** That code is all in [MixerKernel](../Sources/MixerKernel) and the driver's IO functions.
- **A profile switch closes every sheet and question.** The menu bar can switch while one is open, and its answer mustn't land in the other profile. A sheet's logic is in [Draft.swift](../Sources/MacMeeter/Draft.swift), which looks again before it saves.
- **Never choose for the user when a guess could open the wrong microphone.** Moved devices and duplicate apps wait for a decision.
- **Nothing is heard where it isn't sent, not even for a moment, and an added app is always in the mix or playing as usual.** Three fuzz tests check that, one on the audio code and two on the whole engine. Run them for longer after changing either: see [EngineFuzzTests.swift](../Tests/MixerEngineTests/EngineFuzzTests.swift).
- **Nothing depends on particular hardware.** Clock, channels and formats come from what each device reports.

## Scope of the first release

- Manage only what the user adds: single apps, or Desktop audio for all the others together. A send controls that source’s volume in one destination. The row mute affects all its sends. Anything not added keeps its normal playback.
- Up to three physical outputs per profile, any number of physical inputs, and named virtual mixes that other apps can pick as microphones.
- Profiles that can be created, duplicated, switched, renamed and deleted, and save by themselves.
- No recording, effects or per-tab controls.

## 1. Playback control

- [x] A test tool with a stable identity: two stand-in apps to two outputs, a third left alone, measured from what each device is sent. See [live-test.sh](../scripts/live-test.sh).
- [x] Capture is verified for each app before its direct playback is muted. A denied permission is told apart from a paused app, as long as macOS answers a private question about it.
- [x] Clock drift is corrected. Delay, drift, dropouts and CPU use are all reported, and have been [measured](ENGINE.md#measured-on-real-devices) on real devices.
- [x] **Live:** an hour with captured apps, and an hour from one input to three outputs, without an interruption.
- [ ] **Live:** the routing and permission parts of the [hardware checklist](HARDWARE_CHECKLIST.md).

**Passes when** the hour shows independent gains, no duplicate signal, no drift or dropouts, no rerouting when a device is lost, an unaffected third app, and normal playback after quitting and force quitting.

## 2. Physical mixer

- [x] Fresh profiles are empty. Demo data is used only by previews, tests and `--demo`.
- [x] Running apps with their names and icons. Helper processes are credited to their app. Closed apps keep their settings.
- [x] Saved intent is separate from what is available. Each edit compiles to an immutable plan. Gains ramp.
- [x] Sends are summed, then scaled by the output level. Off, 0% and muted stay distinct. Overloads are limited and shown. Meters read real peaks.
- [x] Inputs open only when sent somewhere. Mono and stereo channels can be chosen. Loopback channels are avoided and flagged.
- [x] Desktop audio: every app without a row of its own, and alert sounds. [How it works](ENGINE.md#desktop-audio).
- [x] Three outputs with different clocks and rates, and forty inputs, on simulated devices.
- [x] **Live:** three real outputs at once from one stereo input.
- [ ] **Live:** the same with captured apps and a real microphone.

## 3. Profiles

- [x] The saved format has a version. Unreadable data is set aside before anything replaces it, and one damaged profile doesn't take the others with it.
- [x] Preview profiles are imported with every send off.
- [x] A switch is one checked update. A bad one leaves the last mix playing. Failures name the cause and offer a way forward.
- [x] Mixing continues with the window closed. Stopping and quitting explain what happens to volume.
- [x] Moved devices and duplicate apps wait for approval.
- [ ] **Live:** relaunch, sleep and device changes with profiles in use.

## 4. Virtual microphones

- [x] A driver with independent endpoints, stable identities, several readers and up to 32 endpoints a user, tested in process against a stand-in audio server.
- [x] Silence when the mixer stops, falls behind or crashes. Queued audio is dropped. Users are kept apart.
- [x] Endpoints outlive renames and profile switches, and can be shared between profiles.
- [x] Exclusions are enforced in the plan and again in the engine.
- [x] Installer and remover packages.
- [x] **Live:** the installed driver with test apps, several readers, and a mixer that is killed.
- [ ] **Live:** the rest of the virtual microphone part of the checklist.

The step that used another loopback driver was dropped. MacMeeter's own driver can be tested in process, so it added nothing.

## 5. Remotes

- [x] An iPhone, iPad and Watch app that show and change the running mixer. [How they work](REMOTE.md).
- [x] Pairing by comparing six digits, a key for each device, and nothing open until the user turns it on.
- [x] The same rules as the window: edits land in the profile the user was looking at, and inputs ask before they reach a speaker.
- [x] Tested on simulators: finding the Mac, pairing, controlling it, losing it, and the Watch through the phone.
- [ ] **Live:** real devices. An iPhone Air and a Watch Series 9 pair, connect and control the mixer over Wi-Fi. Still to judge over a longer time: how the crown feels, how fast the Watch answers, and the battery.

## 6. Release

- [x] Automated tests for gain, channels, clipping, exclusions, transitions and silence. A separate checklist for hardware.
- [x] Light and dark appearance, narrow windows and long lists.
- [x] Signed local builds, and a [release script](../scripts/release.sh) that publishes unsigned ones on GitHub.
- [ ] **Later, with a paid Apple Developer account:** the same script notarizes them, so macOS opens them without questions.
- [ ] **Live:** VoiceOver, a clean Mac, upgrade, rollback and removal. Then publish measured latency and known limits.
