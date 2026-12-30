# MacMeeter implementation plan

**Build a small, instrumented audio test first.** Route two applications independently to two physical outputs. Prove that each plays exactly once, an unplugged device stays silent, and quitting restores ordinary playback. Use the results to choose the audio engine before connecting it to the SwiftUI mixer.

**Status, 30 December 2026:** the preview is finished and on `main`. None of the five sections below has been started. Section 1 is next.

## What already works

The macOS 26+ [Swift package](../Package.swift) has a working mixer UI, [Core Audio device discovery](../Sources/MacMeeter/Hardware.swift), a [routing model](../Sources/MacMeeter/Mix.swift) and [locally saved profiles](../Sources/MacMeeter/Profiles.swift). The preview has per-send levels, row and output mutes, output masters, exclusions, editable device labels and icons, and separate physical and virtual groups.

The app list, audio, meters, failure states and virtual devices are simulated. The demo mix, fake levels and fake failures are in [Demo.swift](../Sources/MacMeeter/Demo.swift). The app list is `Source.apps` in the routing model, and the looping meter is [Meter.swift](../Sources/MacMeeter/Meter.swift).

The [existing tests](../Tests/MacMeeterTests) cover model behavior, layout, saving and slider edits in a hosted window. They provide no evidence about audio quality, timing or isolation between real clients.

## Rules the live version must keep

- **Strips draw from snapshots and act on the live mix.** Rows and outputs skip redraws by comparing the values in [MixerState.swift](../Sources/MacMeeter/MixerState.swift). Anything new a strip shows must be added there, or it can go stale. Actions and slider values go through `LiveMix`, never through a snapshot.
- **Every edit reaches the saver as it happens.** Change profiles through the root binding in [MixerView.swift](../Sources/MacMeeter/MixerView.swift). An earlier version saved from `onChange` and could lose the last edit on quit. `ProfileSaver` writes 400 ms after edits pause, at least every 2 seconds, and on quit, deactivation or window close.
- **Device loading at launch stays synchronous.** An asynchronous version hid a one-off 67 ms read, but briefly showed a blank window and could miss a device change.
- **Dragging a slider stays fast.** On the development Mac, each step fell from 14.7 to 5.3 ms, and from 28.8 to 7.9 ms with 21 sources. These are release-build medians from simulated mouse drags. The benchmark is not in the repo, so rebuild it before relying on a comparison.

## First release scope

- Manage only apps the user adds. A send controls that app’s volume in one destination. The row mute affects all its sends. Other apps keep their normal playback.
- Allow **up to three distinct physical outputs per profile**, any number of detected physical input devices, and independently named virtual mixes. Each virtual mix should appear as a microphone another app can select.
- Start with one renameable **Untitled** profile. Keep create, duplicate, switch, rename, delete and autosave. Use hardware names by default and show them beneath custom labels. Keep all controls independent of specific apps or use cases.
- Leave recording, effects, per-browser-tab controls and automatic routing of every running app outside this release.

## 1. Prove playback control

- [ ] Add a small test target with a stable app identity and `NSAudioCaptureUsageDescription`. Follow Apple’s [Core Audio taps sample](https://developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps). Start with one private process tap and one output, then two taps and two outputs. Leave the Mac’s default devices unchanged.
- [ ] Play distinguishable test signals in two apps. Verify capture before suppressing direct playback. Measure each destination with the other muted, then check both together at different gains. Exercise [`mutedWhenTapped`](https://developer.apple.com/documentation/coreaudio/catapmutebehavior), including a paused app, denied access and failed startup. Silence alone cannot distinguish a paused source from a permission failure.
- [ ] Start with a private aggregate device, one clock source and [drift correction](https://support.apple.com/guide/audio-midi-setup/ams094c7edb4/mac) for independent clocks. Measure added latency, drift, dropouts and CPU use. If reconfiguration disrupts healthy routes, compare separate output callbacks with bounded buffers and adaptive resampling.
- [ ] Relaunch a source, change the default output, unplug the active clock device, revoke access, quit normally and force-quit the test app. Check direct playback as well as the mixer’s output. Record any jump back to the source’s original volume.

**Pass when** a one-hour run shows independent gains, no duplicate signal, no accumulating drift or dropouts, and no rerouting to another speaker during device loss. An unmanaged third app must remain unaffected. Verify restoration after exit and document any failure the app cannot control. Keep the measurements and engine decision in the repo. If device loss exposes a private route, resolve that before enabling live playback in the main app.

## 2. Connect the physical mixer

- [ ] Keep demo data in previews and tests. A fresh live profile starts with no managed apps or active input sends. Never activate the preview’s example routes during migration.
- [ ] Replace the fixed app list with running audio processes, names and icons. Persist bundle identity, resolve current process IDs at runtime, and test macOS 26 tap restoration with helper processes and browsers. Exclude MacMeeter itself. Keep closed apps visible with their settings.
- [ ] Separate saved routing intent from runtime availability. Compile each change into an immutable routing snapshot off the audio thread. Preallocate buffers, ramp gain changes, and keep locks, allocation, logging and SwiftUI work out of audio callbacks.
- [ ] Sum enabled sends into each destination, then apply its master gain. Check that a 50% send at 50% master produces 25% of the source amplitude below clipping. Preserve the distinction between off, 0% and muted. Add overload protection and a clip indicator. Feed the meters real pre-send and post-master peaks at a bounded UI refresh rate. Update them outside the strip snapshots, or every peak will redraw its strip.
- [ ] Add `NSMicrophoneUsageDescription` and open only selected inputs after [microphone authorization](https://developer.apple.com/documentation/bundleresources/requesting-authorization-for-media-capture-on-macos). Support mono and stereo channel selection on multichannel interfaces. Leave input sends off initially, warn before monitoring, and avoid including loopback channels by default.
- [ ] Exercise all three outputs with different device clocks and sample rates. Hold unavailable routes silent and reconnect by device UID. Surface unsupported devices and resource limits without imposing an input count cap.

**Pass when** the SwiftUI controls change measured audio on three outputs independently, including with more than three input sources in a test fixture. Muting, unplugging or changing one route must leave the others intact. Verify at least one real microphone and one stereo hardware input.

## 3. Make live profiles safe

- [ ] Do this before changing the saved format: today, profiles that fail to decode are replaced by a new one at launch. Version stored profiles, preserve names, icons, levels and exclusions, and retain the original data if decoding fails. Support for formats older than the first commit has been removed. Require review of ambiguous device or app matches before enabling them.
- [ ] Apply profile changes as one validated routing update. If activation fails, keep the previous safe mix or silence affected routes. Show the actual state and recovery action for each failure.
- [ ] Replace simulation controls with live permission, routing and device status. Keep mixing when the window closes, provide an explicit stop or quit action, and explain when normal app volume will resume.

**Pass when** switching, duplicating, deleting and reopening profiles preserves independent mixes across relaunch, sleep and device changes. A failed load or switch must never open a new microphone route.

## 4. Make virtual outputs usable by other apps

- [ ] Validate one mix through an existing loopback device in a test environment. Confirm that a separate client can select it and receives only the intended sources. Keep this dependency out of the physical mixer.
- [ ] Prototype a MacMeeter-owned virtual input using Apple’s [Audio Server plug-in sample](https://developer.apple.com/documentation/coreaudio/creating-an-audio-server-driver-plug-in). Prove two independent endpoints, concurrent readers, stable device IDs, installation, upgrade and removal before committing to distribution. Measure the practical endpoint limit.
- [ ] Define how the app delivers samples to the plug-in. Test bounded shared buffers, validate the producer and isolate user sessions. Supply silence when the producer disconnects or falls behind.
- [ ] Keep endpoint identity separate from profile names. Define how profiles reuse an endpoint, how an unused endpoint returns silence, and what happens when a client is still connected during rename or removal. Clear queued audio on switches and engine failure.
- [ ] Prevent self-capture and enforce exclusions in the engine. Show which sources reach each virtual mix and whether the endpoint is available. Explain that muting a MacMeeter route cannot mute a client using the hardware directly.

**Pass when** one receiving client gets microphone and music without its own return audio, while a second mix can include that return. Switch profiles with both clients open. Confirm no excluded samples, stale audio or device reselection for retained endpoints.

## 5. Validate and distribute

- [ ] Add deterministic audio-buffer tests for gain, channel mapping, clipping, exclusions, transitions and silence. Keep a separate hardware checklist for latency, drift, reconnects, app restarts, permission changes, sleep and crashes.
- [ ] Verify keyboard and VoiceOver use, light and dark appearance, narrow windows and large source lists. Test a clean Mac with only one physical output and no virtual device installed.
- [ ] Replace the [ad hoc preview build](../scripts/build.sh) with a signed, notarized release. Validate clean install, upgrade, rollback and uninstall, including any virtual audio component. The physical mixer should work independently if that component is absent.

**Release when** a clean install can reproduce the physical and virtual checks above, preserve profiles through an upgrade, and return ordinary playback on exit. Publish measured latency, supported configurations and known limitations with the build.
