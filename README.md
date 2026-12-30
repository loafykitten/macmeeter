<img src="assets/icon.svg" width="64" height="64" alt="">

# MacMeeter

A SwiftUI mixer preview for macOS 26 or later. The preview reads physical device names from Core Audio. Application sources, meters, mixes and virtual outputs are simulated. It never captures audio, changes the Mac’s routing or installs a virtual device.

## Run locally

Open the package in Xcode, or build a local, ad hoc signed app with Swift 6.2 or later and the macOS 26 SDK or later.

```sh
./scripts/build.sh
open .build/MacMeeter.app
swift test
```

Before committing, check formatting and lint. Name the folders for SwiftLint so it skips build output.

```sh
swiftformat --lint .
swiftlint lint --quiet Sources Tests
```

The tests briefly open a mixer window off screen.

## Try the mixer

- Open **Untitled** to rename, duplicate, create or switch profiles. Edits save automatically on this Mac, shortly after you pause and whenever you quit or switch apps. A new profile starts without sources. Duplicating copies the current mix.
- Use **Add source** to add a simulated app or any physical input Core Audio detects. Right-click a source to remove it.
- Use **+** beside **Physical outputs** to add up to three devices per profile. The menu beneath an output name lets you switch devices or remove an output. Unplugging a device leaves its mix silent until it returns.
- Click the name or icon of a physical input or output to customize it. The device name appears under your nickname. Choose **Use device name** to reset the label without changing the icon.
- Click **Send** to add a source to an output. The power button stops that send and remembers its level. Muting an entire row or column leaves its sends in place.
- Use **+** beside **Virtual outputs** to create a named mix. Use **Output settings** to rename it, exclude sources, simulate a disconnect or remove the output. Exclude a receiving app’s own audio to avoid feeding it back to itself.
- Click the virtual output summary at the bottom to inspect which sources reach each mix. When the window is narrow, arrow buttons page through each output group independently.
- Use **Simulated audio** to try device loss and permission changes. Those conditions expire when the app quits.

## Remaining work

The [implementation plan](docs/MACMEETER_PLAN.md) starts with a two-app, two-output audio test and covers the live mixer, profile safety, virtual microphones and release checks. None of that has started yet. The plan also lists the rules any change to the current code should keep.
