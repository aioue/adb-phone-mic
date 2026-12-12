# ADB Phone Mic

A macOS menu bar app that turns each Android phone connected through adb into its own microphone on the Mac.

Website: https://aioue.net/adb-phone-mic/

<img src="docs/img/menu.png" width="306" alt="The app's menu: three phone microphones, Pixel 8a over Wi-Fi live, Pixel 2XL over USB and over Wi-Fi muted">

## What it does

- Each adb connection of a phone becomes a Mac input device named `<phone> USB` or `<phone> WIFI`, for example "Pixel 8a USB". USB debugging and wireless debugging both work. A phone on both has two microphones, and you pick one.
- The audio comes from the phone through [scrcpy](https://github.com/Genymobile/scrcpy) audio capture.
- Every microphone starts muted. A muted microphone does not stream: no scrcpy runs for it. Mute is per phone and per transport, and the app remembers it.
- Each phone has a noise mode:
  - None: the plain microphone.
  - Phone: Android's `mic-voice-communication` source, which applies the phone's own echo cancellation, noise suppression and gain control.
  - RNNoise: [RNNoise](https://github.com/xiph/rnnoise) noise suppression, run on the Mac inside the app (the default). It is applied live and adds at most 10 ms.
- A notification says when a microphone appears, with an Unmute button. The menu bar icon shows idle, live, all muted, and needs attention (adb server down, a driver not loaded, or a phone waiting for a slot).

## Requirements

- An Apple silicon Mac. macOS 26 or later: the binary is built for the macOS version of the machine that builds it, and only macOS 26.7.3 has been tested.
- Xcode Command Line Tools (`swiftc`, `cc`, `clang`, `git`, `curl`). Xcode itself is needed only to rebuild the icons.
- [Homebrew](https://brew.sh) `scrcpy` and `adb` (Android platform-tools). The app and its adb job expect them in `/opt/homebrew/bin`. scrcpy 5.1 or later: tested with 5.1. scrcpy 5.0.1 also works, but its start-up race (see How it works) can crash it, and each crash costs a 10 s retry.
- Android 11 or newer on the phone. scrcpy's [audio documentation](https://github.com/Genymobile/scrcpy/blob/v5.1/doc/audio.md) says audio forwarding needs Android 11 or higher, and on Android 11 the screen must be unlocked when scrcpy starts. This has not been checked for every phone: only the author's phones have been tried.
- USB debugging on the phone, or wireless debugging paired once with `adb pair`.

## Install

### Homebrew

```sh
brew install aioue/tap/adb-phone-mic
brew install --cask android-platform-tools   # adb: a cask cannot be a formula dependency
adb-phone-mic setup
```

Homebrew builds the app and the drivers from source. `adb-phone-mic setup` then does what Homebrew cannot: it asks for sudo to install the drivers and restarts `coreaudiod` (audio drops for a moment), and starts the LaunchAgents. The agent runs the app from Homebrew's folder, so `brew upgrade adb-phone-mic` followed by `adb-phone-mic setup` again is all an update needs. Run `adb-phone-mic uninstall` before `brew uninstall adb-phone-mic`.

The app is signed ad hoc, so after an upgrade macOS asks for its permissions again (see Signing).

### From source

```sh
brew install scrcpy
brew install --cask android-platform-tools
git clone https://github.com/aioue/adb-phone-mic.git
cd adb-phone-mic
make            # builds into build/ and touches nothing else
make install    # asks for sudo to install the drivers
```

`make` downloads RNNoise (checked against a pinned sha256) and BlackHole (a pinned commit, over https), and builds the app and the drivers into `build/`. To build offline, pass them in: `make RNNOISE_TARBALL=<rnnoise-0.2.tar.gz> BLACKHOLE_SRC=<BlackHole checkout at the pinned commit>`. The Homebrew formula does this.

`make install` runs `scripts/adb-phone-mic setup`, which does this:

- Copies `PhoneMic<N>.driver` into `/Library/Audio/Plug-Ins/HAL` (needs sudo) and restarts `coreaudiod`. Audio drops for a moment.
- Copies `Phone Mic.app` to `~/Applications`. On the Mac the app is called Phone Mic. (With Homebrew the app is not copied: the agent runs it from the formula's folder.)
- Writes two LaunchAgents to `~/Library/LaunchAgents` and starts them: `net.aioue.phonemic` (the app, at login) and `net.aioue.phonemic.adb-server` (the adb server). Starting the adb server job runs `adb kill-server` first, so phones on adb drop for a moment.

`make uninstall` (or `adb-phone-mic uninstall`) removes all of that. It keeps `~/Library/Logs/PhoneMic` and `~/Library/Application Support/PhoneMic`.

Settings go on the command line, for example `make SLOTS=2` or `make LOG_DIR=~/Library/Logs/Other`. See the top of the Makefile.

### Signing

By default the app is signed ad hoc (`SIGN_IDENTITY=-`). An ad-hoc signature is the binary's hash, so every rebuild looks like a new app to macOS, and privacy grants given to the old build are lost. A stable self-signed identity keeps them:

```sh
scripts/setup-signing.sh      # once, in a Terminal on the Mac: macOS shows a trust dialog
make SIGN_IDENTITY="Phone Mic Signing" KEYCHAIN=~/Library/Keychains/login.keychain-db install
```

The script takes `CERT_NAME`, `KEYCHAIN` and `KEYCHAIN_PASS_FILE` from the environment. See its header.

## Permissions it asks for

macOS asks for these as they come up. They have been seen on the author's Mac, not checked on others.

- Local Network, for phones on wireless debugging. Without it adb fails with "No route to host".
- Notifications, for the microphone-found and problem notices.
- Removable volumes: macOS can ask whether adb may use one. If the adb server runs under launchd, the question names adb itself, so one Allow lasts until Homebrew updates platform-tools.

## Using it

Open the menu bar icon. The top row shows the state, with the app's version at the right. Each microphone has a row with a round mute toggle. A row's submenu sets the noise mode and copies the phone's serial. Other items: Mute all (Unmute all when every microphone is muted), Sound Input settings, Open log (click to open the log; its submenu has Clear logs), and Quit.

Quit unloads the LaunchAgent, so the app stays quit until the next login. The microphones stay listed, silent. Opening the app starts it again.

## How it works

- Slots. There is a pool of `SLOTS` drivers (default 4: two phones, each on USB and Wi-Fi), each a copy of the BlackHole audio driver built with its own names and UUIDs. The devices of a slot exist only while the app gives it a connection. A connection beyond the pool waits, shown in the menu, until a slot frees. `SLOTS` is 1 to 9.
- Per slot, the driver has a hidden output, "Phone Mic feed N", looped into the named input. The app plays the phone's audio into the feed, and apps read it from the input.
- A phone's name is set at run time. The driver remembers it across a `coreaudiod` restart or a reboot.
- A connection that leaves adb keeps its microphone, silent, for 60 s, so a re-plug or a Wi-Fi reconnect does not end a recording. A connection that returns in that time gets the same microphone. A shown microphone is never renamed, because renaming means hiding the device, which ends any recording from it.
- Restarting the app keeps the microphones too. On SIGTERM it only stops scrcpy and touches no Core Audio. At the next start, a connection whose name matches a shown microphone takes it over, and unclaimed ones are hidden after 60 s.
- Streaming. Per connection the app runs `scrcpy --no-video --no-window --no-control --no-audio-playback --audio-codec=raw --record=<fifo> --record-format=wav`, reads the 48 kHz 16-bit stereo PCM from the FIFO into a ring buffer, and plays it with a Core Audio output unit bound to the slot's feed. Raw PCM is needed for WAV and spares the phone an encoder.
- Buffer. The buffer holds 100 ms before it plays. scrcpy writes every 20 ms or so, but the phones pause: up to 81 ms over USB and about 170 ms over Wi-Fi were measured on the author's phones, and 60 ms gave 1 to 3 dropouts a minute. When the buffer runs dry, only the missing audio is silence and later audio plays late, so the buffer grows to cover the next pause.
- Clock drift. The phones' clocks ran about 200 ppm fast against the Mac's, about 12 ms more audio a minute, so the app plays slightly faster or slower than 48 kHz (at most 0.1 %, resampled with a windowed-sinc kernel) to hold the buffer at its target: 100 ms, or the longest pause of the last few minutes when that is longer, so a link that pauses long keeps the buffer that rides the pauses out. Without it, latency climbed to 400 ms in about 25 minutes and then dropped back at once, an audible skip. Above 400 ms (a burst after a long stall) the oldest audio is still dropped.
- No App Nap. A napped app's readers paused for up to 400 ms.
- scrcpy recorder priority. scrcpy lowers the thread that writes the FIFO to the lowest priority. When the Mac was busy, every stream then paused 100 to 300 ms at once. The app loads `scrcpy-recorder-priority.dylib` into scrcpy only, which keeps that thread at normal priority. See the header of `src/scrcpy-recorder-priority.c`.
- A scrcpy that delivers nothing for 20 s is restarted, and one that exits is restarted after 10 s. Since scrcpy 5.1 the phone also ends the stream when a send to the Mac blocks for 10 s (a half-open USB or Wi-Fi link). scrcpy 5.0.1 had a start-up race that could crash it ([#7181](https://github.com/Genymobile/scrcpy/issues/7181)), which the app used to retry after 1.5 s. 5.1 fixes it: two streams started at once from one phone, with the Mac busy, crashed 6 times in 17 starts with 5.0.1 and 0 times in 40 with 5.1.
- The adb server runs as its own LaunchAgent. Without it, whichever client finds no server forks one, which then belongs to that client and dies with it. The app and its scrcpy children set `ADB_SERVER_SOCKET=tcp:127.0.0.1:5037`, so adb fails instead of forking a server of its own when the job is down. The reasons are in `packaging/adb-server.plist.in` and `src/phone-mic-agent.swift`.
- The log is `~/Library/Logs/PhoneMic/phone-mic.log`. The app writes and rotates it: daily, or at 10 MB, keeping three files. Every minute it logs each streaming slot's underruns, trims, longest pause, buffer fill (min, mean and max), target and drift correction rate.

Design notes. There is no Rust or other native capture feeder: Android capture runs as Java through `app_process`, and the dropouts were Mac-side scheduling in scrcpy's client, not the language. A possible later change is to have the app launch the scrcpy server jar itself and read its packets from a socket, which would drop scrcpy's client, the FIFO, the WAV parser and the priority library. If you change the streaming, measure it against a load test (8 busy threads, 2 s every 6 s) as the priority library was.

## Troubleshooting

- No microphone appears: `adb devices` must list the phone as `device`, and the phone must be unlocked on Android 11. Then read `~/Library/Logs/PhoneMic/phone-mic.log`.
- "adb server not running" in the menu: check `launchctl print gui/$(id -u)/net.aioue.phonemic.adb-server` and `~/Library/Logs/PhoneMic/adb-server.log`.
- A "driver not loaded" warning: `coreaudiod` has not loaded `PhoneMic<N>.driver`. Reinstalling the drivers restarts it.
- All audio stops answering: `coreaudiod` can hang. A plain `killall coreaudiod` was ignored when it did; `sudo killall -9 coreaudiod` recovered it. The driver is patched to avoid the hangs seen so far (see `driver/build-driver.sh`).
- Wireless phone not found: pair it once with `adb pair`. The app then connects to phones that advertise wireless debugging.
- A sample notification per connected microphone: `kill -USR1 <pid of phone-mic>`.
- Open the menu without clicking the menu bar icon (for a full menu bar, or a screenshot): `kill -USR2 <pid of phone-mic>`. Escape closes it.

## Layout

- `src/`: the agent (Swift), the RNNoise bridging header, the scrcpy priority library (C).
- `driver/`: builds the `PhoneMic<N>.driver` bundles from BlackHole.
- `icon/`: renders the icons (needs Xcode); the results are committed in `resources/`.
- `packaging/`: `Info.plist` and LaunchAgent templates.
- `scripts/`: the signing identity setup and the driver installer.

## Licence

MIT, see `LICENSE`, except `driver/build-driver.sh`, which is GPL-3.0 (`driver/LICENSE-GPL-3.0`) because its patches carry BlackHole source. Third-party software and licences, including the GPL-3.0 drivers that `make` builds from BlackHole, are in `THIRD_PARTY_NOTICES.md`.
