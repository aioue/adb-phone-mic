#!/usr/bin/env bash
# Rebuild Phone Mic's icons: render-icons.swift draws the neon phone-with-mic layer
# (PhoneMic.icon/Assets/phone-mic.png) and the menu bar template
# icons (../resources/tray/tray-<state>[@2x].png), then actool compiles PhoneMic.icon.
# Cyberpunk style: near-black fill, Liquid Glass, specular highlight and
# shadow turned off in icon.json so the glyph reads as flat neon.
#
# Why the new format: macOS 26 draws an old-style .icns icon shrunk on a grey tile in System
# Settings (Accessibility, Login Items) and elsewhere. An icon compiled from a .icon into
# Assets.car, named by CFBundleIconName, fills the full rounded square. The .icns actool writes
# alongside is the fallback for CFBundleIconFile on older macOS.
#
# The outputs (../resources/Assets.car, ../resources/PhoneMic.icns, ../resources/tray/*.png) are
# committed, so building the app needs no Xcode; only this rebuild does (actool ships with Xcode, not
# the Command Line Tools). Run it after editing the source, then `make`. Icon Composer.app opens
# PhoneMic.icon too.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
out="$(mktemp -d)"
trap 'rm -rf "${out}"' EXIT
res="${here}/../resources"
mkdir -p "${res}/tray"
/usr/bin/swift "${here}/render-icons.swift" "${here}/PhoneMic.icon/Assets/phone-mic.png" "${res}/tray"
xcrun actool --compile "${out}" --platform macosx --minimum-deployment-target 13.0 \
  --app-icon PhoneMic --output-partial-info-plist "${out}/partial.plist" "${here}/PhoneMic.icon" >/dev/null
cp "${out}/Assets.car" "${out}/PhoneMic.icns" "${res}"
echo "wrote ${res}/Assets.car, ${res}/PhoneMic.icns and ${res}/tray"
