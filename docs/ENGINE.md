# How the audio engine works

```mermaid
flowchart LR
    A[App] -->|process tap| CA[Capture]
    M[Microphone] --> CM[Capture]
    CA --> S1[Send] --> O1[Output 1 mix] --> D1[Speakers]
    CA --> S2[Send] --> O2[Virtual mix]
    CM --> S3[Send] --> O2
    O2 --> F[Hidden feed] --> V[Virtual microphone] --> R[Any recording app]
```

| Piece | Where | Job |
| --- | --- | --- |
| Mix | [Mix.swift](../Sources/MacMeeter/Mix.swift) | What the user wants. This is what profiles save. |
| Route plan | [RoutePlan.swift](../Sources/MixerEngine/RoutePlan.swift) | An immutable copy of the mix for the engine, made after every edit and checked before use. |
| Engine | [MixerEngine.swift](../Sources/MixerEngine/MixerEngine.swift) | Opens, connects, watches and closes devices to match the latest plan. |
| Core Audio | [CoreAudioBackend.swift](../Sources/MixerEngine/CoreAudioBackend.swift) | The only code that touches devices and taps. Tests swap it for simulated ones. |
| Kernel | [MixerKernel](../Sources/MixerKernel) | The C code that runs on audio threads. It never allocates, locks, logs or waits. |
| Driver | [driver.c](../Sources/VirtualAudioDriver/driver.c) | Publishes virtual microphones. Optional. |

## Why each device has its own callback

Every source has its own capture and every output its own callback. Between them is about a second of history, which each send reads at its own pace, resampling slightly to follow the source's clock.

The plan suggested starting with one aggregate device and Core Audio's drift correction, then switching if reconfiguring it disturbed healthy routes. An aggregate has to be rebuilt to add a tap, because one attached later is silently ignored. Rebuilding interrupts everything in it. Losing the device that clocks it does the same. Separate callbacks avoid both by design, and all of their behaviour can be tested without hardware.

**Real devices and captured apps have borne this out: closing and reopening one never disturbed the others.**

## Rules that keep it safe

- **Each app is heard before it is muted.** macOS delivers silence, not an error, when capture is denied or a tap doesn't work. So an app's taps only listen at first, and it plays as usual. Once it has been heard, it is muted and its sends open. It stays trusted through relaunches, new helpers and audio server restarts.
- **A tap that is no use lets its app go.** If its device changed and no other opens, it is closed, because it would go on muting the app. If it stopped without a word, whatever it covered has to be heard again before it is muted, as if it were new. The rest of the app stays as it is.
- **What keeps failing is given a rest.** A device or tap that opens but soon stops again is tried less and less often, up to every 30 seconds.
- **Losing permission lets every app go at once**, whether or not another tap can be opened. macOS has no public way to ask. Nothing heard before counts as proof afterwards. If the private one stops working, a lost permission looks like a pause. **Reconnect** in a quiet app's menu lets that one app play as usual until it is heard again.
- **Apps are muted only while MacMeeter reads them** (`mutedWhenTapped`). A crash or force quit gives them their sound back.
- **Nothing is rerouted.** If an output goes away, its mix is silent until it returns. It is never sent to another speaker.
- **Taking away comes first.** A new plan turns down whatever it allows less of before it opens anything.
- **One gain per route.** A route ramps the product of its send and its output. Ramping them separately would let sound through while one mute replaces the other.
- **Microphones open last**, only after an output that wants them is open, and close with the last one.
- **An input is only ever the channels the user picked.** An interface's own app can switch loopback on or off, which moves its channels along. The same number could then be another microphone or the Mac's own sound. So the device's channel names are kept from when the user picked, and compared each time the input opens. If the picked channels aren't plainly the same ones, it stays closed until the user picks again. While it is open, news of any change to a device's inputs stops the capture at once, until the engine has looked.
- **A bad plan is refused whole**, and the previous mix keeps playing.
- **A new tap opens before the old one closes**, so an app is never heard twice or let go in between.
- **What is playing is reported as playing.** If one helper of an app can't be captured, the rest of the app is still in the mix, and the window says so. Someone may be about to join a call.
- **A failed question isn't an answer.** If macOS can't list processes, nothing is taken to have quit. If it can't describe a device's inputs, the device isn't opened.
- **What was captured while a send was off or muted stays unheard.** The mixer plays a little behind, so there is always some on its way. A send that opens asks the capture for the first frame from that moment on, because only the capture knows when each block was recorded. It does so even after a mute too short for the audio thread to notice. One that closes fades out within what was captured before.
- **Old sound is never replayed.** A send never goes back past what it has played, and one that ran dry skips to what comes after the pause. A reader that was held up drops the block if the history changed underneath it. After an output stopped for a while, as when the Mac sleeps, it starts again from silence with only what is captured from then on.
- **The driver never calls the audio server from inside a property setter.** Doing so can hang all audio on the Mac. See [BlackHole issue 910](https://github.com/ExistentialAudio/BlackHole/issues/910).

## Desktop audio

The desktop is one row in the mixer, but not one capture. The engine replaces it in the plan with an ordinary source for each app that has none of its own, at the desktop’s levels: see [DesktopApps](../Sources/MixerEngine/DesktopApps.swift). So every rule above holds for each of those apps.

macOS can also tap everything but a list of processes, and other mixers have you play into a virtual output device. Neither was used:

- A tap of everything can’t be told that a new helper belongs to an app that is kept out of a mix. For a moment that app would be heard there.
- With an output device, sound stops when the mixer does, apps that choose their own output are missed, and the volume keys stop working.

| Behaviour | Reason |
| --- | --- |
| An app is captured once it first plays, and then until it quits. | A Mac lists 30 to 60 processes that could play something. Most never do. |
| macOS says when a process starts to play or record. | Waiting for the next look, once a second, would leave the first sound outside the mix for longer. |
| An app is never sent to a microphone while it records from it. | On a call, people would hear themselves. It is turned down as soon as macOS says that the app has changed, without waiting for the engine. |
| Nothing goes from the desktop to a microphone unless it is certain who is recording from it. | Any app could be. The window says when that is why something is missing. |
| An app that is given a row of its own plays on without a break. | Its source has the same name either way, so its tap and routes are kept. |
| An app excluded from an output stays excluded without a row. | The exclusion is by app. |
| Processes that belong to no app count too, such as the one that plays alert sounds. | They are part of what the Mac plays. If it isn’t clear that one belongs to no app, it plays as usual. |
| VoiceOver is left alone, by its name. Not tried yet. | Muting it could leave someone unable to unmute it. |

## Things macOS does that shaped this

| Behaviour | Response |
| --- | --- |
| A tap can't change which processes it covers. | Helpers found together share a tap. Ones that start later get another. Each tap is judged by its own sound. |
| Tapping by bundle ID misses Safari's audio process. | Processes are found live and credited to the app they run from, or failing that, the app responsible for them. |
| Opening the first tap waits until someone answers the permission prompt. Measured on macOS 27.3. | Devices open on the engine's own queue, so the window stays usable. Turning down, muting and switching off don't wait for it: [RouteLevels](../Sources/MixerEngine/RouteLevels.swift) applies them at once. Other changes do. |
| Buffer sizes are private to each process. Measured on macOS 27.3. | Latency settings don't affect other apps using the same device. |
| A tap may never run without an output device beside it. | Each tap is clocked by the built-in speakers, which can't be unplugged. Macs without them use the default output, then any other. |
| macOS 26 taps can go silent after some minutes. | An app that was heard, still says it is playing, and is silent for 8 seconds gets a new tap. After three tries it is shown as quiet, because a pause looks the same. **Reconnect** in its menu starts over. |
| Open devices keep a Mac awake. | MacMeeter opts out, and opens an output only when something can use it. |
| A listener block can't be removed from Swift, though the call reports success. | [PropertyWatch](../Sources/MixerEngine/PropertyWatch.swift) uses the C callback instead. |
| Core Audio calls listeners from the thread that announces new taps. | Listeners never wait. One that did would stop taps from opening. |
| Listeners don't survive the audio server restarting, and process numbers are reused. | Listeners are added again, processes are looked up afresh, and everything is reopened. |

Two private functions are used, each with a fallback if it disappears: one names the app responsible for a helper process, the other reads whether capture is allowed.

## Virtual microphones

Each endpoint is two devices on one clock: a microphone any app can choose, and a hidden output that only MacMeeter may play into. Audio written at a sample time is read back at the same sample time. Anything never written reads as silence, so a late, stopped or crashed mixer can't leave old audio behind.

- An endpoint's identity never changes. Renaming it keeps apps connected.
- Profiles that use the same endpoint share one microphone. One that only an inactive profile uses stays available and silent. It is removed when no profile uses it.
- Stopping the feed drops whatever was queued.
- Each person logged in has their own endpoints, up to 32 each for four people. One person's MacMeeter can't change or feed another's. Everyone sees all of them, so a name two people share has its owner's name added.
- One MacMeeter at a time may feed an endpoint. The check is by bundle identifier. That stops mistakes, not a hostile program running as the same user. A new feed starts only after the last one's writes are over.
- With two people logged in, one can't hear the other's mix. Only its owner's apps can start a microphone, because the server may read it once for everyone who has. An app whose owner can't be identified can't start it either. A new feed never reveals what the last one left.
- The app uses only the driver version it was built with, and offers to update any other. **Change the version in both the header and the driver's Info.plist whenever the driver changes after a release.**

## Evidence so far

Everything here runs in `swift test` without opening an audio device.

| Checked on simulated clocks | Result |
| --- | --- |
| 50% send at 50% output | 25% of the source, within 0.0001 |
| Seven rate pairs from 8 to 192 kHz | Noise and distortion at least 80 dB under the tone |
| Clocks 400 ppm apart, late callbacks | No dropouts in 180 seconds. Delay constant. |
| Three physical outputs and a virtual one, two apps, two inputs | Each output has only its own sends, at the right level |
| Unplug, relaunch, freeze or switch one route | Other routes play on without a restart |
| Loud mix, 2.8 times over full scale | Limited to full scale, with the clip light on |
| Swapping mutes, revoking a send, changing latency, muting while a tap opens | No sample gets through, and no app is released |
| Losing permission while no new tap will open | Every app plays as usual |
| Pauses from 5 ms to 5 s in a source or an output, with its clock stopped, running or reset | Nothing old is heard again |
| Random mutes, exclusions, unplugging, relaunches, lost permission, slow taps, late callbacks and jumping clocks, 230,000 changes in all | Nothing from a source is heard where it isn't sent |
| Readers at the very edge of the history while it is rewritten | Whole or dropped, never mixed. No data races under the thread sanitizer. |
| Driver with 32 endpoints, several readers and users, bad input, endpoints replaced and feeds handed over during playback | No leaks between endpoints, feeds or users |

[Benchmarks](../scripts/benchmark.sh) on an M2 Max: mixing 16 sources takes about 32 µs of each 5.3 ms callback.

## Measured on real devices

On an M2 Max with macOS 27.3. The reports are in [docs/measurements](measurements).

**[Two captured apps](measurements/2026-12-30-apps-hour.md)** to a USB interface and the built-in speakers for an hour, with a third app left alone:

| | Result |
| --- | --- |
| Levels | Each app only where it was sent, at the exact level. Nothing heard twice. |
| Pausing, relaunching and muting one app | The other's route carried on untouched |
| The whole hour, measured without a break | No gaps, clicks or changes in level. No interruptions. |
| Delay in the mixer, on Balanced | 20 to 21 ms |
| Quitting and force quitting | Both apps went back to playing normally |
| CPU, with the measuring | 1.3% of one core |

**[Desktop audio](measurements/2026-12-31-desktop.md)** with the three test apps, on the USB interface:

| | Result |
| --- | --- |
| Every app, and an alert sound | In the mix, at the desktop’s level |
| Giving one app its own row, and taking it away | Not one bad sample, for that app or the others |

**[The installed driver](measurements/2026-12-31-microphone.md)**, without a certificate, as in a release:

| | Result |
| --- | --- |
| Installing it | Sound stopped for about two seconds |
| Two microphones, and two processes on one of them | Each heard exactly what was sent, without a gap for a minute |
| An app in the desktop starts to record from a microphone | Out of its mix before the next measurement, an eighth of a second later |
| Killing the mixer | Silence at once, and no loop |
| Starting it again | Back, without choosing the microphone again |

**[One stereo USB input](measurements/2026-12-30-devices-hour.md)** to a USB interface, the built-in speakers and a display for an hour:

| | Result |
| --- | --- |
| Delay in the mixer, by Latency setting | Low 13 to 19 ms, Balanced 24 to 31 ms, Safe 42 to 48 ms |
| Drift from the input's clock | Under 1 ppm on the other USB device, 8 ppm on the others. All corrected. |
| Closing and reopening each output in turn | No interruption on the others |
| The whole hour | Every second of the input arrived. No interruptions. |
| Mixing | 6 µs a callback on average, 17 µs at worst, with 5.3 ms available |
| CPU | 1% of one core |

## Still to be measured on real devices

Work through the [hardware checklist](HARDWARE_CHECKLIST.md). Until then, treat these as open:

- Taps on everyday apps. The captured ones were made for the test.
- Latency from end to end. The devices add their own to the mixer's share above.
- Unplugging, sleep, and other Macs and devices.
- Virtual microphones in everyday call and recording apps, for longer than a minute, and with two people logged in.
