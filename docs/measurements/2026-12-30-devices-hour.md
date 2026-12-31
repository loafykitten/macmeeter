# Real device test

macOS Version 27.3.1 (Build 26C91), 2026-12-30T22:46:45Z.
From USB device at 48000 Hz to:

- USB device 2 at 48000 Hz
- Built-in device at 48000 Hz
- Display at 48000 Hz

| Result | Check | Measured |
| --- | --- | --- |
| Pass | The input and every output open | 3 of 3 outputs |
| Pass | Latency setting works on USB device 2 | 12.5, 24.1 and 41.8 ms in the mixer |
| Pass | Latency setting works on Built-in device | 13.8, 25.4 and 43.1 ms in the mixer |
| Pass | Latency setting works on Display | 18.9, 30.5 and 48.2 ms in the mixer |
| Pass | Closing USB device 2 leaves the rest alone | 0 interruptions |
| Pass | Closing Built-in device leaves the rest alone | 0 interruptions |
| Pass | Closing Display leaves the rest alone | 0 interruptions |
| Pass | No interruptions on USB device 2 in 60 minutes | 0 |
| Pass | The input to USB device 2 arrived whole | 3600.2 of 3600.2 seconds |
| Pass | Drift on USB device 2 is under 500 ppm | at most 0.6 ppm |
| Info | USB device 2 | 21.0 ms in the mixer, mixing 5.7 µs on average and 13 at worst, 187 callbacks a second |
| Pass | No interruptions on Built-in device in 60 minutes | 0 |
| Pass | The input to Built-in device arrived whole | 3600.2 of 3600.2 seconds |
| Pass | Drift on Built-in device is under 500 ppm | at most 7.4 ppm |
| Info | Built-in device | 21.8 ms in the mixer, mixing 5.7 µs on average and 15 at worst, 187 callbacks a second |
| Pass | No interruptions on Display in 60 minutes | 0 |
| Pass | The input to Display arrived whole | 3600.2 of 3600.2 seconds |
| Pass | Drift on Display is under 500 ppm | at most 7.7 ppm |
| Info | Display | 26.9 ms in the mixer, mixing 5.8 µs on average and 17 at worst, 187 callbacks a second |
| Info | CPU | 0.97% of one core |

Everything passed.
