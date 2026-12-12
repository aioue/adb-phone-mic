# Third-party notices

ADB Phone Mic itself is MIT licensed (see LICENSE). It uses the software below.

## RNNoise (BSD-3-Clause)

The RNNoise noise mode uses [RNNoise](https://github.com/xiph/rnnoise), version 0.2. The Makefile
downloads the release tarball, checks its sha256, builds `librnnoise.a` and links it statically into the
app, so RNNoise's code and model data are in the app binary. BSD-3-Clause requires its notice with binary
distributions, so the build copies RNNoise's `COPYING` into the app bundle as
`Contents/Resources/RNNoise-COPYING.txt`. The same text, from the 0.2 tarball:

    Copyright (c) 2007-2017, 2024 Jean-Marc Valin
    Copyright (c) 2023 Amazon
    Copyright (c) 2017, Mozilla
    Copyright (c) 2005-2017, Xiph.Org Foundation
    Copyright (c) 2003-2004, Mark Borgerding

    Redistribution and use in source and binary forms, with or without
    modification, are permitted provided that the following conditions
    are met:

    - Redistributions of source code must retain the above copyright
    notice, this list of conditions and the following disclaimer.

    - Redistributions in binary form must reproduce the above copyright
    notice, this list of conditions and the following disclaimer in the
    documentation and/or other materials provided with the distribution.

    - Neither the name of the Xiph.Org Foundation nor the names of its
    contributors may be used to endorse or promote products derived from
    this software without specific prior written permission.

    THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
    ``AS IS'' AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
    LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
    A PARTICULAR PURPOSE ARE DISCLAIMED.  IN NO EVENT SHALL THE FOUNDATION
    OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
    SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
    LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
    DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
    THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
    (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
    OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

## BlackHole (GPL-3.0)

Each microphone slot is a Core Audio driver, `PhoneMic<N>.driver`. `driver/build-driver.sh` builds it from
the source of [BlackHole](https://github.com/ExistentialAudio/BlackHole) by Existential Audio Inc.,
fetched at build time from a pinned commit (`BLACKHOLE_REV` in the Makefile; v0.7.2-9-g6008d29). The script
changes the names and UUIDs and patches the source: it makes the input device report a name set at run
time, remembers that name across restarts, and queues three calls back into `coreaudiod` that otherwise
hung it (the script's comments say why).

- Licence: BlackHole's source is GPL-3.0, so each built driver is GPL-3.0 too. Its corresponding source
  is the pinned BlackHole commit plus `driver/build-driver.sh` in this repo. BlackHole's copyright
  notice stays in the source the script compiles.
- `driver/build-driver.sh` itself is GPL-3.0 (full text in `driver/LICENSE-GPL-3.0`), not MIT like the
  rest of this repo: its patches carry fragments of BlackHole's source.
- No driver binaries are distributed in this repo. They are built on your machine by `make`.
- The app does not link or include the driver. It talks to it through Core Audio, as any app talks to an
  audio device. The app and the driver are separate works.
- Naming. BlackHole's `LICENSE` at the pinned commit says: "The BlackHole name, logo, package design,
  artwork, trademarks, and related branding are the property of Existential Audio Inc. All rights
  reserved." and "The GNU General Public License v3.0 does not grant permission to use the BlackHole name,
  logo, trademarks, or branding for modified versions, unofficial builds, or third-party distributions
  without prior written permission from Existential Audio Inc." Its README says of non-GPL use: "BlackHole
  is licensed under GPL-3.0. You can use BlackHole as long as your app is also licensed as GPL-3.0. For all
  other applications please contact Existential Audio directly", and tells people who customise it to
  change `kDriver_Name`, `kPlugIn_BundleID` and `kPlugIn_Icon`. The ADB Phone Mic drivers follow that: they
  use their own names (`PhoneMic<N>`, "Phone Mic <N>"), bundle ids (`net.aioue.phonemic.driver<N>`) and
  manufacturer name, and no BlackHole icon is included. ADB Phone Mic is not made, endorsed or supported by
  Existential Audio. Internal code symbols such as `BlackHole_Create` remain inside the driver, as the
  factory function name.

## scrcpy and adb (Apache-2.0)

ADB Phone Mic runs [scrcpy](https://github.com/Genymobile/scrcpy) (Apache-2.0) and `adb` (Android platform-tools)
as separate programs, installed from Homebrew. They are not bundled or redistributed here. The
`scrcpy-recorder-priority.dylib` that the app loads into scrcpy is this repo's own code
(`src/scrcpy-recorder-priority.c`).

## Apple SF Symbols and the app icon

At run time the menu uses SF Symbols through the system API (`NSImage(systemSymbolName:)`), which Apple
allows inside an app. No SF Symbols glyph is copied into this repo. The app icon and the menu bar glyph are
drawn in code (`icon/render-icons.swift`) without SF Symbols.
