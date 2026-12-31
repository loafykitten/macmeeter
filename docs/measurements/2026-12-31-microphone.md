# Virtual microphone test

macOS Version 27.3.1 (Build 26C91), 2026-12-31T15:53:25Z.
Tones at -110.0 dB, measured from what the microphones deliver.

| Result | Check | Measured |
| --- | --- | --- |
| Pass | The driver is installed and up to date | ready |
| Pass | Before it records, an app is in the desktop | 1.0 of 1.0 seconds, 0 bad stretches, 0 breaks, lost track 0 times, at most -116.0 dB, -122.0 dB, -122.0 dB |
| Pass | Once it records, it is out of that microphone within half a second | heard in 1 eighths of a second |
| Pass | And it stays out | 1.0 of 1.0 seconds, 0 bad stretches, 0 breaks, lost track 0 times, at most -116.0 dB, -122.0 dB, -274.6 dB |
| Pass | Two microphones at once, each with its own mix | 1.0 of 1.0 seconds, 0 bad stretches, 0 breaks, lost track 0 times, at most -116.0 dB, -118.0 dB, -262.3 dB |
| Pass | Clean and level for 1 minutes | 60.0 of 60.0 seconds, 0 bad stretches, 0 breaks, lost track 0 times |
| Pass | The same for another process on one of them | 60.0 of 60.0 seconds, 0 bad stretches, 0 breaks, lost track 0 times |
| Pass | Silent at once when the mixer is killed | 1.0 of 1.0 seconds, 0 bad stretches, 0 breaks, lost track 0 times, at most silent, silent, silent |
| Pass | And it stays silent | 3.0 of 3.0 seconds, 0 bad stretches, 0 breaks, lost track 0 times, at most silent, silent, silent |
| Pass | Back when the mixer is, without choosing the microphone again | 1.0 of 1.0 seconds, 0 bad stretches, 0 breaks, lost track 0 times, at most -116.0 dB, -118.0 dB, -266.0 dB |

Everything measured passed.
