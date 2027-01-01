# How the remotes work

The iPhone, iPad and Watch apps show the mixer that runs on the Mac, and ask it for changes. **They never carry sound.** Names, levels and app icons travel, encrypted.

```mermaid
flowchart LR
    W[Watch] <-->|WatchConnectivity| P[iPhone]
    P <-->|local network| R[RemoteControl]
    I[iPad] <-->|local network| R
    R <--> M[MixerModel]
```

| Piece | Where | Job |
| --- | --- | --- |
| What both sides share | [MixerRemote](../Sources/MixerRemote) | The mix as a remote sees it, commands, pairing, the connection |
| Mac | [RemoteControl.swift](../Sources/MacMeeter/RemoteControl.swift) | Listens for devices that are allowed, and sends them what changes |
| | [RemoteBridge.swift](../Sources/MacMeeter/RemoteBridge.swift) | The mix as remotes see it, and what they may do to it |
| | [PairingHost.swift](../Sources/MacMeeter/PairingHost.swift) | Meets new devices |
| iPhone and iPad | [Mobile/Phone](../Mobile/Phone) | One app. Windows from 700 points wide get the Mac's grid, narrower ones a column of it. |
| Watch | [Mobile/Watch](../Mobile/Watch) | Asks the phone, which passes everything on |

## Rules that keep it safe

- **It is off until the user turns it on**, and then only devices they have allowed can connect.
- **A remote's edits go the same way as the window's**, through `MixerModel` and the same checks. Its sheets use the same [Draft](../Sources/MacMeeter/Draft.swift).
- **What a remote shows is always a little behind, so every command says what it was meant for**: the profile, the device that is each output, and the channels that are each input. If any has changed, the Mac refuses. Someone may have put speakers where the headphones were, or picked another microphone of the same interface, and an unmute, a drag or an answer meant for the one mustn't be heard on the other. Only what silences something is done all the same. See [RemotePlace](../Sources/MixerRemote/RemotePlace.swift) and [RemoteRaceTests](../Tests/MacMeeterTests/RemoteRaceTests.swift).
- **On the screen it works the same way.** Views act through `perform`, which belongs to the place they were drawn for. When that changes, drags and questions end, and so does a turn of the crown. So do those in the Mac's window, because a remote can change things under them too.
- **Nothing can be changed until the Mac has said how things are now**, on every new connection.
- **An edit says only what it changes.** A sheet that was open while someone else excluded a source mustn't let it back in, or bring back a name it had. If it would let something through to another device by now, it asks again.
- **Other channels of an input come out only where the user saw it go.** If someone has sent it to one more output meanwhile, picking another microphone is refused. So is picking another device for an output that plays an input the user didn't see there.
- **A mute looks done at once, but pale until the Mac has answered the last one**, and only then does it tap the finger or the wrist. One that hasn't been sent when the watch's screen goes dark goes along with its goodbye. Nothing else does.
- **Switches say what they should become, never "toggle".** One that arrives twice does no harm.
- **Nothing starts on an output without a device.** Whichever was plugged in next would play it.
- **Nothing is done later than the user meant it, or in another order.** Whatever the Mac hasn't answered when the connection drops is forgotten. The phone gives up on a Mac that owes it an answer, or levels, and says nothing for three seconds. Each command carries that moment, and the Mac does nothing after it. The phone does nothing the watch asked for more than six seconds ago. What came after it may count on it, so that isn't done either: both start over.
- **A slider never jumps to the finger.** It moves by as much as the finger does. Nothing around it moves until the finger lifts. Mutes still show, because the other hand may be on one.
- **Three things ask first:** sending an input to a physical output, which can feed back, and stopping the mixer or reconnecting an app, which can make apps louder in a room the user isn't in.
- **Channels picked from an old list are refused.** The same number could now be another microphone.
- **What belongs to the Mac stays there:** the driver's installer, macOS permissions and backups. Their notices show on remotes, without those buttons.

## Pairing

The Mac looks for new devices only while its **Add a device** sheet is open. Both sides swap one-time public keys, then show six digits made from the whole exchange. The user checks that they match and allows it on the Mac.

Someone in between would have to replace the keys, and the digits would differ. Neither side can steer them: the Mac commits to its random number before it sees the phone's. That leaves an impostor one guess in a million, each needing a yes from the user. Bluetooth pairs headphones the same way. The code is in [Pairing.swift](../Sources/MixerRemote/Pairing.swift).

Each device gets a key of its own. From then on both sides prove they have it before anything else is said (TLS 1.2 with a pre-shared key, and fresh keys for each connection). Removing a device closes every connection and stops accepting its key. The others are back within a second.

- The phone keeps its keys in the keychain, on that device only.
- The Mac keeps them with its other settings, in a file only that user can read. In the keychain, unsigned builds would ask for a password after every update.

## Keeping it fast

- **Levels travel alone.** While a slider moves, only its new level is sent, and only that slider redraws. UIKit draws the sliders and meters, as AppKit does on the Mac.
- **A change shows at once** and settles on what the Mac says. See [MixerStore](../Sources/MixerRemote/MixerStore.swift).
- **Whatever can wait is merged.** If the network is still busy with the last message, the next one holds everything since.
- **Meters are one byte each**, 15 times a second, and only while someone can see them: in front on a phone, or on a watch with the wrist up. Reading the engine's levels starts them over, so the window and the remotes share one reader.

## The watch

watchOS keeps ordinary apps off the network, so the watch goes through its iPhone. It asks several times a second while its screen is on, and the phone answers with whatever is new. There is one question at a time, so nothing arrives in the wrong order. A question also wakes the phone's app, which holds its connection to the Mac until the watch has been quiet for ten seconds.

## Work on it

```sh
swift test --filter Remote                              # the protocol, and a phone's client against a real model
REMOTE_HOST=600 swift test --filter hostsAMixer         # a made-up mixer for simulators to pair with
xcodebuild -project Mobile/MacMeeter.xcodeproj -scheme MacMeeter \
    -destination 'platform=iOS Simulator,name=iPhone Air' test
xcodebuild -project Mobile/MacMeeter.xcodeproj -scheme "MacMeeter Watch" \
    -destination 'platform=watchOS Simulator,name=Apple Watch Series 12 (46mm)' test
```

**On your own watch,** run the scheme "MacMeeter Watch". With watchOS 26, that needs the iPhone on a cable and both unlocked, and Developer Mode only appears on the watch after it has been asked to trust the Mac. Don't unpair the watch in Xcode: getting it back takes another round of that. If Xcode calls it unavailable, unplug the phone and plug it in again.

`-demo busy -show source` opens a made-up mix on one screen. See [Launch.swift](../Mobile/Shared/Launch.swift).

**Watch and phone simulators only talk after some persuasion.** Boot the watch before the phone, and wait until `xcrun simctl list pairs` says connected. If messages never arrive, the phone is missing a service. Start it with `xcrun simctl spawn <phone> launchctl enable user/501/com.apple.appconduitd`, then `launchctl bootstrap` with its file from the runtime's `NanoLaunchDaemons`. Answers can take seconds there, nearly all of it between the simulators.
