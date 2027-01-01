# TBDisplay

Use an Apple silicon iMac as an extended display for a MacBook, over a direct Thunderbolt cable.

## Why I made this

I have an M1 24-inch iMac and a MacBook Pro. Older iMacs could act as a monitor for another Mac through Target Display Mode, but Apple dropped it for iMacs with Apple silicon, so the iMac screen sat unused beside my MacBook.

AirPlay to Mac was the built-in way round it. It worked, but the picture was poor, and it got worse over several hours of use. That was the minor, constant annoyance this project fixes for me.

So I wrote two small macOS apps. The server runs on the MacBook, creates a virtual display and streams it as hardware HEVC. The client runs on the iMac and shows the stream full screen. It solves one small problem for one pair of machines. I am sharing it in case it helps someone with the same problem.

## How it looks on the MacBook

The iMac appears in System Settings, Displays, as "iMac via Thunderbolt". It is an extended display with the full 4480 x 2520 panel available and 2240 x 1260 as the default.

<img src="docs/displays-settings.png" alt="macOS System Settings on the MacBook, Displays pane, showing iMac via Thunderbolt as an extended display set to 2240 x 1260 (Default)" width="420">

## What it does

- Streams at the iMac's full native resolution (4480 x 2520 on the 24-inch iMac), shown as a 2240 x 1260 Retina desktop.
- Keeps the picture steady over long sessions: at most two frames are in flight, and a newer frame replaces a waiting one, so delay does not build up.
- Draws the pointer on the iMac itself. The MacBook sends where the pointer is and what it looks like as two small messages, so the pointer moves without waiting for a video frame.
- Encrypts the link (TLS 1.2, ECDHE-PSK with ChaCha20-Poly1305) with a pairing key shared by the two Macs.
- Pairs without copying files: the MacBook and the iMac each show a six-digit code, and you confirm they match.
- Accepts connections only over the Thunderbolt Bridge (`bridge0`) unless you choose another way in **Connect over**: Wi-Fi or Ethernet (a wired adapter, which includes a USB network link between the Macs). Set the same choice on both Macs. If they differ, the iMac window says which one the MacBook accepts.
- Optionally forwards the iMac's keyboard and mouse to the MacBook. Tick "Control the MacBook with this keyboard and mouse" on the iMac and allow it in the MacBook's menu bar item. Control-Option-Command-Q quits the iMac app.
- Hides the iMac's own pointer over the picture.
- Rides out short drops. The MacBook keeps the extra display for 10 seconds after a connection is lost, so windows are not moved back to the MacBook screen. **Disconnect** removes it at once.
- Recovers by itself. The apps retry with a short back-off, the MacBook restarts a failed listener or a stalled video encoder or session, and the iMac clears a stuck video layer.
- Wakes a sleeping iMac from the MacBook (see below).
- Leaves sound alone. Audio stays on the MacBook.

## Measured results (one pair of machines)

On an M5 MacBook Pro and an M1 24-inch iMac, glass-to-glass latency was about 68 ms. I measured it by filming a millisecond clock on both screens at 240 fps (65 to 70 ms across four readings, each reading about plus or minus 8 ms). A 30-minute run stayed connected with no growth in delay. I have not tested other Mac models, other macOS versions or other cables, so treat these numbers as one data point.

To repeat the measurement, open `Tests/latency_clock.html` in two browser windows, put one on each screen, and film both.

## Requirements

- Both Macs: Apple silicon, macOS 14 or later.
- A Thunderbolt or USB4 cable between them (a charging cable is not enough).
- Xcode command line tools, to build from source.

## Install

Download the notarised disk image from the [latest release](https://github.com/rsutcliffe/TBDisplay/releases/latest). Drag **TBDisplay Server** to Applications on the MacBook and **TBDisplay Client** to Applications on the iMac. Update both Macs together.

## Build and run

```
./build.sh              builds both apps into ./build
./build.sh test         runs the unit checks
Tests/all.sh            runs the quiet test groups (nothing opens a window)
Tests/test_lists.sh     checks every unit test file is wired into all three test runners
Tests/all.sh full       runs everything, including the groups that drive real windows
```

Copy `build/TBDisplay Client.app` to the iMac and open it. Open `build/TBDisplay Server.app` on the MacBook. macOS asks for Screen Recording permission on the MacBook, and Local Network permission on both. Choose "Pair a new Mac..." in the MacBook's menu bar item, then "Pair with MacBook..." on the iMac, and check that both screens show the same code.

`Package.swift` exposes the shared code and the unit tests, so you can open the folder in Xcode. The two apps themselves are built by `build.sh`. `Resources/make-icon.sh` regenerates the app icon.

## Two Macs on one iMac

The iMac can be paired with more than one Mac, for example one on each of its Thunderbolt ports. Pair each Mac the usual way: pairing with a second Mac leaves the first one paired. The two Macs must have different names (System Settings > General > About).

- The iMac's window gains a **Show** pop-up listing the Macs it knows. Choose one and the iMac goes to it.
- While a picture is on screen, Control-Option-Command-M switches to the next Mac.
- The iMac remembers the Mac you chose. If that Mac is not there, or refuses, it shows the other one.

## Waking the iMac

A sleeping iMac runs no TBDisplay, so the MacBook wakes it. Once an iMac has connected, the MacBook saves its Mac address and the interface it used. Choose **Wake iMac** in the MacBook's menu bar item, or leave **Wake iMac automatically** ticked and it is sent when TBDisplay starts and when the MacBook wakes (unless the iMac is already connected). The server log says what was sent and whether the iMac connected within 60 seconds.

- Switch on **Wake for network access** on the iMac (System Settings, Battery or Energy).
- The wake is a Wake-on-LAN magic packet. Whether a sleeping Mac accepts it over a given connection depends on the Mac and macOS, and I have not measured it for the Thunderbolt Bridge. If it does not work over Thunderbolt, try Ethernet or Wi-Fi in **Connect over**.

## Where things are kept

- Pairing key: `~/Library/Application Support/tbdisplay/pairing-key`, owner-only. On the iMac, each paired Mac's key is in `~/Library/Application Support/tbdisplay/keys/`, in a file named after that Mac, and a key replaced by pairing is kept beside it with `.previous` on the end. A `pairing-key` file from an earlier version, or one copied from the MacBook, still works for any Mac with no file of its own.
- Saved position of the virtual display: `~/Library/Application Support/tbdisplay/layout.json`.
- Logs: `~/Library/Logs/TBDisplay/server.log` and `client.log`, owner-only, up to 1 MB each with one older copy. "Show log" in the server menu and in the client window opens the folder.
- Preferences (first-run flag, whether an iMac has ever connected, the iMac's Mac address for waking it): the apps' own defaults, under `local.tbdisplay.server` and `local.tbdisplay.client`.
- "Open at login" is a checkbox in each app. It only works when the app runs from the Applications folder, not from Downloads or straight from the disk image, so move it there and reopen it. macOS may then ask you to allow it in System Settings.

## If it will not connect

Press **Check connection...** in the iMac window. The iMac really tries to reach the MacBook over the connection chosen in **Connect over**, and the top line of the report says why it cannot: the MacBook cannot be seen, it is visible only over another kind of connection, it did not answer, it does not accept this iMac's pairing key, or it sent its own reason (for example that it is paused or accepts another connection). The cable and Thunderbolt Bridge findings follow underneath. If the MacBook answers, a complaint about another cable is shown as a note.

On the MacBook, the same button shows what the MacBook knows: whether it is paused, which connection it accepts, and whether an iMac has ever connected. Choosing **Disconnect** in the MacBook's menu pauses it until you choose **Allow connections**. While it is paused it tells any iMac that asks, so the iMac window says so. `tbdisplay-client --check` prints the iMac's report in Terminal.

If the Thunderbolt link will not form, run `Scripts/tb-recover.sh` on the MacBook. It reads both Macs over SSH, tries a few software steps in order (cycle the bridge interfaces, switch the Thunderbolt Bridge service off and on, and with `--include-sleep` a sleep and wake of the iMac), and logs which one, if any, brought the link back in `~/Library/Logs/TBDisplay/recover.log`. It looks for the iMac as `iMac.local`; if yours has another name, add `--imac NAME.local`. None of this is documented by Apple. Cutting the iMac's power for 30 seconds is the only fix known to work so far.

## Updates

TBDisplay checks GitHub for a newer release. Choose "Check for updates..." in the MacBook's menu bar item. The iMac client has no button for it: it checks quietly at launch, at most once a day, and shows "TBDisplay X is available" as a link to the release page when there is a newer one. The MacBook does the same through an "Update available" menu item. Untick "Check for updates automatically" to stop the daily check.

- The check is one request to GitHub's public API (`api.github.com`). It sends the app name and version and nothing else.
- It never downloads or installs anything. It opens the release page in your browser, and you install the notarised disk image yourself. It ignores any link that is not this project's own release page.
- For maintainers: the check compares the running version (`appVersion` in `Sources/Shared/Shared.swift`) with the tag of the latest published release. Tag each release `v<appVersion>`, for example `v1.8.0`, and publish it as a normal release, not a draft or pre-release.

## Environment variables

None are needed to use the apps. They exist so the tests do not touch your real settings, and they are trusted input.

| Variable | Meaning |
|---|---|
| `TBDISPLAY_KEY_FILE` | Path of the pairing key file |
| `TBDISPLAY_LAYOUT_FILE` | Path of the saved display position file |
| `TBDISPLAY_LOG_DIR` | Folder for the log files |
| `TBDISPLAY_PREFS_SUITE` | Name of the preferences suite to use |
| `TBDISPLAY_PAIR_PORT` | Pairing port (default 47802) |
| `TBDISPLAY_LOCKOUT_SECONDS` | How long a client is blocked after repeated failed attempts (default 60) |

## Limits you should know about

- It uses Apple's private `CGVirtualDisplay` interface, which is undocumented. A macOS update could break it without notice, and apps using it cannot be distributed through the Mac App Store.
- While the "Pair a new Mac" window is open (at most 120 seconds), the MacBook accepts pairing connections on every network, including Wi-Fi, so pairing works wherever the two Macs can see each other. Someone else on the same network could take the single pairing slot first. They would get the key only if you clicked "Yes, it matches" when the iMac was not showing the same code, so only click Yes when both screens show the same six digits. The streaming port accepts only the Thunderbolt Bridge by default, so a copied key alone does not give a Wi-Fi visitor your screen. Choosing Wi-Fi or Ethernet in **Connect over** lets other devices on that network reach the streaming port, with the pairing key and the encrypted link as the only protection, so leave it on Thunderbolt unless you need the other way. If you ever suspect a key was taken, choose "Create new pairing key..." in the server menu.
- The pairing protocol and the encrypted link have had internal security reviews but no external professional audit. Do not rely on it to protect anything sensitive.
- After a Thunderbolt cable was unplugged and plugged back in, the link did not return on my test pair until the iMac was restarted. The apps show advice about this, but it is a macOS or hardware behaviour, not something the apps fix.
- No audio, one iMac per MacBook, and no support for Intel Macs or macOS versions before 14.

## Releasing your own build

`Scripts/release.sh` builds, signs with a Developer ID Application certificate, makes a disk image, notarises it with Apple and staples the result. It needs your own certificate and a saved `notarytool` profile named `notary` (or set `NOTARY_PROFILE`).

## Licence

MIT. See `LICENSE`.
