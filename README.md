<img src="assets/icon.svg" width="64" height="64" alt="">

# MacMeeter

A mixer for the apps and microphones on your Mac. Give each one its own volume in each output, and send any mix to other apps as a virtual microphone. For macOS 26 or later.

<picture>
  <source media="(prefers-color-scheme: light)" srcset="docs/images/mixer-light.png">
  <img src="docs/images/mixer-dark.png" width="1040" alt="The mixer window. Each row is an app or microphone, each column an output, and every crossing has its own volume.">
</picture>

<sub>Pictures show made-up apps, devices and levels.</sub>

- Send an app to your headphones at 80% and your speakers at 30%, at the same time.
- Control everything else on the Mac as one source, **Desktop audio**, without changing your system output.
- Mix up to three physical outputs and any number of microphones and interfaces.
- Create virtual microphones, and keep a call's own sound out of the mix that goes back to it.
- Save each setup as a profile.
- Work it all from your [iPhone, iPad or Apple Watch](#use-it-from-your-iphone-ipad-or-apple-watch).

Only what you add is affected. Everything else plays as usual, and your default devices never change. Nothing is recorded, and no sound leaves your Mac.

> [!IMPORTANT]
> MacMeeter is new. It has been [measured on one Mac](docs/ENGINE.md#measured-on-real-devices): an hour of captured apps, an hour of a real input, and the virtual microphones for a minute, without an interruption. Other Macs and many everyday apps haven’t been tried. See [what is left](docs/MACMEETER_PLAN.md).

## Install it

1. Download the zip from [Releases](https://github.com/loafykitten/macmeeter/releases), open it, and move MacMeeter to your Applications folder.
2. MacMeeter has no Apple developer certificate, so macOS blocks downloaded copies. If you trust this one, allow it in Terminal:

   ```sh
   xattr -dr com.apple.quarantine /Applications/MacMeeter.app
   ```

   Or try to open it, then choose **Open Anyway** in System Settings › Privacy & Security. The driver’s installer will need the same.

**To update,** quit MacMeeter and replace it with the new version. Your profiles stay. macOS takes each unsigned version for a new app, so it asks for audio permission again. If it doesn’t ask and nothing is captured, run `tccutil reset All io.github.loafykitten.MacMeeter` and reopen it.

## Build it

You need Xcode with Swift 6.2 or later and the macOS 26 SDK.

```sh
scripts/build.sh
open .build/MacMeeter.app
```

The script signs with your Apple Development or Developer ID certificate if you have one. Without one, macOS asks for audio permission again after every build. `scripts/release.sh` makes the unsigned zip for GitHub, and with `--publish` it releases it.

To look around without touching any audio, run the demo:

```sh
.build/MacMeeter.app/Contents/MacOS/MacMeeter --demo
```

## Use it

1. **Add source** lists open apps and connected inputs. A new app is sent to your first output at 100%, under that output's own level. A new input goes nowhere until you send it somewhere.
2. macOS asks to capture audio when you add the first app, and for the microphone when you first send an input. Each app keeps playing as usual until MacMeeter has heard it once.
3. Click **Send** to put a source in another output. The power button stops that send and remembers its level. Muting a row or column leaves its sends in place.
4. Use **+** to add outputs. The menu under an output's name switches its device or removes it. An unplugged output stays silent until it returns, and is never sent anywhere else.
5. **Mixing** in the toolbar stops and starts everything. Closing the window doesn't. When you stop or quit, added apps go straight back to their own volume and output.

<img src="docs/images/levels.gif" width="1040" alt="Music is turned down in the headphones and up on the speakers. Voice Chat is muted and unmuted. The game is sent to the speakers too.">

**Desktop audio** is every app you don’t add by itself, plus alert sounds, whichever output they use. It is at the top of **Add source**. Apps you add keep their own row, and leave it. The first sound of each other app may play as usual for a moment.

<img src="docs/images/desktop.gif" width="1040" alt="Desktop audio is chosen from Add source, turned down in the headphones, and sent to the speakers.">

**Interfaces with several inputs:** click the input's name to choose one channel or a pair. Channels the device names as loopback are never chosen for you, because they carry your Mac's own sound. A device that doesn't name its channels can't be recognised.

**Virtual microphones** need a small driver. Press **Set up…** under a virtual output. macOS asks for your password, and all sound stops for a moment while it installs. Then choose the microphone by name in any app. If you send it the call app’s own row, everyone on the call hears themselves, so exclude that app in the microphone’s settings. Desktop audio leaves it out by itself, for as long as the app is recording from that microphone. To remove the driver, use **View options**.

**Latency** is in **View options**. Low is best for hearing yourself. Safe leaves more room on a busy Mac.

## Use it from your iPhone, iPad or Apple Watch

<img src="docs/images/remotes.png" width="1040" alt="The same mixer on an iPad, an iPhone and an Apple Watch. The iPad has the Mac’s grid. The iPhone shows one output and its apps. The Watch shows one level, for the crown.">

1. On the Mac, choose **Remote control…** in **View options**, then **Add a device…**.
2. Open MacMeeter on the iPhone or iPad and choose your Mac.
3. Check that both show the same six digits, and click **Allow** on the Mac.

- **iPhone:** pick an output at the bottom, then drag. Tap an app’s name to see it in every output.
- **iPad:** the Mac’s mixer, at the size of a finger. So is an iPhone turned sideways.
- **Watch:** turn the crown. Swipe for another output. It connects through your iPhone, which has to be nearby.

Sliders move by as much as your finger does, so touching one never makes it jump. Both devices need to be on the same network. The sound itself stays on the Mac.

**The apps aren’t on the App Store.** You need Xcode 27 and an Apple account to put them on your own devices. Make `Mobile/Local.xcconfig` with your team, and an identifier nobody else uses:

```
DEVELOPMENT_TEAM = ABCDE12345
BUNDLE_ID = com.example.MacMeeter
```

Then open `Mobile/MacMeeter.xcodeproj`, choose your iPhone and press Run. With a free account, Apple makes you do that again every seven days. They need iOS 26 and watchOS 26 or later.

## Limits

- Up to three physical outputs per profile, and 32 virtual microphones across all your profiles.
- All tabs in a browser share one level.
- Recording, effects and automatic routing are not included.
- Muting here can't mute an app that uses a microphone directly.

## Work on it

```sh
swift test                                   # makes no sound; opens one window off screen
swift test --sanitize=thread --scratch-path .build/tsan
swiftformat --lint . && swiftlint lint --quiet Sources Tests
scripts/benchmark.sh                         # makes no sound
SNAPSHOTS=/tmp/mixer swift test --filter drawsSnapshots
scripts/live-test.sh list                    # `run` uses your real outputs
```

[How the engine works](docs/ENGINE.md) · [How the remotes work](docs/REMOTE.md) · [Hardware checklist](docs/HARDWARE_CHECKLIST.md) · [Plan](docs/MACMEETER_PLAN.md)

## License

[MIT](LICENSE)
