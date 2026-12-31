# Virtual microphone test

macOS Version 27.3.1 (Build 26C91), 2026-12-31T15:21:41Z.
Tones at -110.0 dB, measured from what the microphones deliver.

| Result | Check | Measured |
| --- | --- | --- |
| Pass | The driver is installed and up to date | ready |
| Pass | Before it records, an app is in the desktop | -116.0 dB, -122.0 dB, -122.0 dB |
| Pass | While it records, it isn’t sent to that microphone | -116.0 dB, -122.0 dB, -273.3 dB |
| Info | From opening the microphone until it was out | about 0 eighths of a second |
| Pass | Two microphones at once | -116.0 dB, -122.0 dB, -279.5 dB; -116.0 dB, -122.0 dB, -286.4 dB |
| Pass | Another process hears the same | -116.0 dB, -122.0 dB, -284.9 dB |
| Pass | Clean and level for 1 minutes | 0 bad stretches, 0 breaks, lost track 0 times |
| Pass | Silent at once when the mixer is killed | silent, silent, silent |
| Pass | And it stays silent | silent, silent, silent |
| Pass | Back when the mixer is, without choosing the microphone again | -116.0 dB, -122.0 dB, -272.5 dB; -116.0 dB, -122.0 dB, -276.5 dB |

Everything measured passed.
