# Hardware checklist

Simulated clocks can't answer these. Record the Mac, macOS version, devices and date beside each result, and keep [live test](../scripts/live-test.sh) reports in `docs/measurements/`.

## Automated, on real devices

```sh
scripts/live-test.sh list
scripts/live-test.sh run --first UID --second UID --minutes 60
```

`run` plays three tones 110 dB below full scale, which nobody can hear, and captures only its own test apps. It covers levels, muting, pausing, relaunching, CPU, quitting, force quitting, and an app that isn't managed. For the whole run it measures both channels of every device without a break, and fails if any of it is missing. It notices a gap of 32 frames, a skip, a click or a 2% change in level.

Add `--loopback` if the default output is an interface that offers its own playback as input channels. It is the only proof that a muted app is really off its own output, because taps still hear apps that are muted. Its tones are 60 dB down and can be heard faintly. It keeps only how loud each tone is, never the sound.

`devices` sends one real input to up to three real outputs, 110 dB down. It captures no apps, so it needs only microphone access. It checks that every route survives a latency change and the others closing, then watches for dropouts and drift.

```sh
scripts/live-test.sh devices --input UID --outputs 'UID;UID;UID' --minutes 60
```

`microphone` tests the installed driver. Quit MacMeeter first, because only one mixer can feed the microphones. It checks two microphones, two processes on one of them, that an app in the desktop isn't sent to a microphone it records from, and a mixer that is killed and comes back.

```sh
scripts/live-test.sh microphone --minutes 60
```

## Routing

- [x] The hour-long live test passes on two outputs with separate clocks.
- [ ] Three outputs at different sample rates, with more than three inputs.
- [ ] Unplug each output, and the one that is the system default. Its mix goes silent, nothing moves to another speaker, the others don't flinch, and it returns when plugged back in.
- [ ] Change the default output, and a device's sample rate, while mixing.
- [ ] A Bluetooth output, an HDMI or DisplayPort output, and an AirPlay output.
- [ ] A Mac with one output and nothing else installed. A Mac without built-in speakers.

## Apps

- [ ] Safari, Chrome and Firefox, including the first sound after launch.
- [ ] A call app whose helper starts late. An app opened after MacMeeter.
- [ ] Quit and reopen a managed app. Note any moment it plays at its own volume.
- [ ] Leave a tapped app playing for an hour, to catch taps that go silent.
- [ ] Two copies of one app.

## Desktop audio

- [x] The test’s own apps and an alert sound, on one output.
- [ ] Everyday apps, for a day. Note any app whose first sound is a nuisance, and CPU with ten apps captured.
- [ ] A call on a virtual microphone that the desktop is sent to. The other side never hears itself. The same with FaceTime.
- [ ] VoiceOver keeps talking while the desktop is muted.

## Permission

- [ ] First launch: say no to audio capture. Apps play normally and MacMeeter says why.
- [ ] Allow it, press Try again, and check the handover.
- [ ] Turn it off again while mixing. The same for the microphone.

## Inputs

- [ ] One real microphone and one stereo input.
- [ ] A single channel, and a pair, of an interface with more than two.

## Virtual microphones

- [x] Install the driver. Sound was interrupted for about two seconds.
- [ ] Install it with MacMeeter open. **Set up…** goes away by itself.
- [ ] Upgrade and remove it.
- [x] The `microphone` test passes for a minute.
- [ ] Pick the microphone in two everyday apps at once, and two endpoints in two apps.
- [ ] A call gets the microphone and music without its own return. A second mix includes the return.
- [ ] Switch profiles, rename and remove an endpoint while apps are recording.
- [ ] Force quit MacMeeter while an app records. It hears silence, not a loop.
- [ ] Log in as a second user and check that neither hears the other.
- [ ] Read `log show --predicate 'process CONTAINS "Core-Audio-Driver"'` for sandbox refusals.

## Living with it

- [ ] Sleep and wake while mixing. Leave the Mac idle and check that it still sleeps by itself.
- [ ] Close the window, keep mixing, and reopen it from the menu bar and the Dock.
- [ ] Force quit. Apps play normally at once.
- [ ] VoiceOver and keyboard alone: add a source, change a level, mute, switch profiles.
- [ ] Measure latency end to end at each Latency setting.

## Remotes

- [ ] Pair an iPhone and an iPad. The first time, iOS asks about the local network. Say no, then allow it in Settings.
- [ ] Drag a slider on the phone while listening. It follows the finger, without steps or delay.
- [ ] Work the Watch with the phone locked in a pocket. Note how long the first screen takes, and how the crown feels.
- [ ] Walk out of range and back. Put the Mac to sleep and wake it. Lock the phone and unlock it.
- [ ] Two devices at once, and the Mac’s own window. All three agree.
- [ ] An iPad on a stand for an evening: its battery, and the Mac’s CPU with meters showing.
- [ ] VoiceOver on the phone and the Watch: change a level, mute, switch profiles.
- [ ] Remove a device. It says so, and can be added again.

## Release

- [ ] Download a release on another Mac and follow the README’s steps, both ways of allowing it, and the driver.
- [ ] Update from one unsigned release to the next. macOS asks for permission again, and capture works.
- [ ] Install over an older version and check that profiles survive. Go back a version, then remove everything.
