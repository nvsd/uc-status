# UC Status

A macOS menu bar app that shows whether Universal Control is connected, and fixes it when it isn't.

Universal Control lets one keyboard and mouse work across two Macs. When it stops working, the cause is usually a stuck background service or a dropped wireless link. UC Status checks for those and puts the fix one click away.

## What it shows

- **Menu bar icon.** A pointer with rays when connected, a slashed pointer when not, and motion lines while a fix runs.
- **Status line.** "Connected", or "Not Connected" with the first thing it found wrong.
- **Other Mac.** Whether the other Mac is linked, nearby but not linked, or not found.
- **Diagnostics.** Universal Control, the Continuity services, the wireless link (AWDL), Wi-Fi, Bluetooth, Handoff, AirDrop, and Tailscale if it is installed. Also the last Universal Control error from the system log.

## Fixes

Listed from mildest to strongest. The one that matches the problem is marked "Suggested".

| Fix | What it does |
| --- | --- |
| Restart Universal Control | Quits `UniversalControl`. macOS starts it again. |
| Restart Continuity Services | Does the same, and also restarts `sharingd` and `rapportd`. |
| Reset Wireless Link… | Turns `awdl0` off and on, then restarts Universal Control. Asks for an admin password. |
| Disconnect Tailscale | Shown only when Tailscale is installed. |

## Build and run

You need macOS 14 or later and the Xcode command line tools.

```bash
./build.sh
```

```bash
open UCStatus.app
```

To start it at login, add `UCStatus.app` under System Settings › General › Login Items.

For a text version of one check, without the menu:

```bash
UCStatus.app/Contents/MacOS/UCStatus --dump
```

## How it works

It is one Swift file with no dependencies. Every 20 seconds, and whenever the menu opens, it runs standard tools (`pgrep`, `ifconfig`, `networksetup`, `log show`) and reads Universal Control's own log lines to tell whether the other Mac is linked.

Those log lines are not a public API, so that part may need updating after a macOS release. It has only been tested on macOS 27.
