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

**This choice rests on simulation and other projects' reports so far. The live test below has to confirm it.**

## Rules that keep it safe

- **Capture is proven before anything is muted.** macOS delivers silence, not an error, when capture is denied. Until some app has been heard through a tap, taps only listen and their sends stay silent. If capture is denied, apps keep playing normally.
- **Apps are muted only while MacMeeter reads them** (`mutedWhenTapped`). A crash or force quit gives them their sound back.
- **Nothing is rerouted.** If an output goes away, its mix is silent until it returns. It is never sent to another speaker.
- **Microphones open last**, only after an output that wants them is open, and close with the last one.
- **A bad plan is refused whole**, and the previous mix keeps playing.
- **A new tap opens before the old one closes**, so an app is never heard twice or let go in between.
- **The driver never calls the audio server from inside a property setter.** Doing so can hang all audio on the Mac. See [BlackHole issue 910](https://github.com/ExistentialAudio/BlackHole/issues/910).

## Things macOS does that shaped this

| Behaviour | Response |
| --- | --- |
| A tap can't change which processes it covers. | Each new helper process gets its own tap. |
| Tapping by bundle ID misses Safari's audio process. | Processes are found live and credited to the app responsible for them. |
| A tap may never run without an output device beside it. | Each tap is clocked by the built-in speakers, which can't be unplugged. Macs without them use the default output. |
| macOS 26 taps can go silent after some minutes. | An app that was heard and still plays, but arrives silent for 8 seconds, gets a new tap. This stops after three tries, because a quiet app looks the same. |
| Open devices keep a Mac awake. | MacMeeter opts out, and opens an output only when something can use it. |

Two private functions are used, each with a fallback if it disappears: one names the app responsible for a helper process, the other reads whether capture is allowed.

## Virtual microphones

Each endpoint is two devices on one clock: a microphone any app can choose, and a hidden output that only MacMeeter may play into. Audio written at a sample time is read back at the same sample time. Anything never written reads as silence, so a late, stopped or crashed mixer can't leave old audio behind.

- An endpoint's identity never changes. Renaming it keeps apps connected.
- Profiles that use the same endpoint share one microphone. One that only an inactive profile uses stays available and silent. It is removed when no profile uses it.
- Stopping the feed drops whatever was queued.
- One MacMeeter at a time may feed an endpoint. The check is by bundle identifier. That stops mistakes, not a hostile program running as the same user.
- With two people logged in, one can't hear the other's mix.
- There can be 32 endpoints.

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
| Driver with 32 endpoints, several readers, bad input | No leaks between endpoints, no stale audio |

[Benchmarks](../scripts/benchmark.sh) on an M2 Max: mixing 16 sources takes about 56 µs of each 5.3 ms callback.

## Still to be measured on real devices

Run `scripts/live-test.sh`, then work through the [hardware checklist](HARDWARE_CHECKLIST.md). Until then, treat these as open:

- Whether taps, muting and handover behave as described on real apps.
- Real latency. By design the mixer adds roughly three and a half buffers, or about 19 ms at the Balanced setting, on top of the devices' own delay.
- Drift and dropouts over an hour.
- Whether the installed driver works in the audio server's sandbox.
