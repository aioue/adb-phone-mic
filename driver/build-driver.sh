#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
# Licence: GPL-3.0 (driver/LICENSE-GPL-3.0), unlike the rest of this repo (MIT): the patches below
# carry fragments of BlackHole's GPL-3.0 source, so this script is a modification of it.
# Builds PhoneMic<slot>.driver, a copy of the BlackHole virtual audio driver
# (https://github.com/ExistentialAudio/BlackHole, GPL-3.0) for Phone Mic. One driver per slot, so
# each connected phone is its own microphone; each copy has its own names, UIDs and factory UUID.
# Why a separate driver and not BlackHole 2ch: BlackHole 2ch stays a plain "goes nowhere" output,
# while this one carries only the phone's microphone. Two devices share one loopback buffer:
#   "Phone Mic feed <slot>" (output only, UID PhoneMic<slot>_2_UID, hidden): the phone-mic agent plays
#   the phone's audio (scrcpy's PCM) into it, finding it by UID. Hidden (kDevice2_IsHidden) so it is
#   in no output list (Sound settings, per-app audio tools, app pickers): nothing but the agent should play
#   into it, and a visible feed per slot was clutter that invited picking it as a speaker.
#   "Phone ..." (input only, UID PhoneMic<slot>_UID): the microphone apps pick. Its name is the box
#   name, set at run time and kept in the driver's storage, so it survives a coreaudiod restart.
# Both exist only while the box is "acquired"; the agent acquires it when it gives the slot an adb
# connection and names it "<phone> USB" or "<phone> WIFI" (e.g. "Pixel 8a USB").
# Usage: build-driver.sh <BlackHole source checkout> <output dir> <slot 1-9>   (prints the .driver path)
# Environment: PHONEMIC_MANUFACTURER sets the manufacturer name the devices report in Core Audio
# (default "Phone Mic"). An installed driver with a different value counts as a different build.
# Licence: the built driver is a modified copy of BlackHole's source, so it is GPL-3.0 (see
# THIRD_PARTY_NOTICES.md). BlackHole's LICENSE reserves its name and branding: the built driver shows
# only Phone Mic names, and nothing here may present it as a BlackHole product.
set -euo pipefail
src=$1
out=$2
slot=$3
[[ $slot =~ ^[1-9]$ ]] || { echo "slot must be 1-9" >&2; exit 2; }
# Factory UUID per slot (last digit). The type UUID below is Apple's AudioServerPlugIn type.
factory="7C1F2E4A-6B0D-4C55-9A31-2F8E5D0B9C7$slot"
c="$src/BlackHole/BlackHole.c"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$c" "$work/PhoneMic.c"

# The input device reports the box name (set by the agent) instead of a fixed name.
perl -0pi -e 's/static CFStringRef get_device_name\(void\)\s*\{ RETURN_FORMATTED_STRING\(kDevice_Name\) \}/static CFStringRef get_device_name(void)      { if(gBox_Name != NULL) { CFRetain(gBox_Name); return gBox_Name; } RETURN_FORMATTED_STRING(kDevice_Name) }/' "$work/PhoneMic.c"
perl -0pi -e 's/gBox_Name = CFSTR\("BlackHole Box"\);/gBox_Name = CFSTR(kDevice_Name);/' "$work/PhoneMic.c"
grep -q 'if(gBox_Name != NULL) { CFRetain(gBox_Name); return gBox_Name; }' "$work/PhoneMic.c" || { echo "patch failed: get_device_name" >&2; exit 1; }
grep -q 'gBox_Name = CFSTR(kDevice_Name);' "$work/PhoneMic.c" || { echo "patch failed: default box name" >&2; exit 1; }

# Stock BlackHole persists the acquired state with gPlugIn_Host->WriteToStorage, synchronously, from
# inside SetBoxPropertyData(kAudioBoxPropertyAcquired). The driver runs in its own Core Audio driver
# service process, so that is a blocking call back into coreaudiod made while coreaudiod waits for
# the set to return. Hiding or showing a box then hung coreaudiod for every client (2026-12-05 21:33,
# 2026-12-07 02:33 and 02:49; `sample` of the driver service showed BlackHole_SetBoxPropertyData
# blocked in Host_Interface::write_to_storage; SIGTERM to coreaudiod was ignored, only
# `killall -9 coreaudiod` recovered). Moving the write outside gPlugIn_StateMutex did not help.
# Fix: queue the write on a serial queue so the set returns first. Queued under the lock, so writes
# keep the order of the sets; the value is captured, not re-read. CopyFromStorage at init still
# reads it back. The queue is shared with the box-name write below (one file-scope function, so
# acquired and name writes stay in the order of the sets).
perl -0pi -e 's/(static AudioServerPlugInHostRef\s+gPlugIn_Host\s*=\s*NULL;)/$1\nstatic dispatch_queue_t phoneMicStorageQueue(void) { static dispatch_queue_t q; static dispatch_once_t once; dispatch_once(&once, ^{ q = dispatch_queue_create("net.aioue.phonemic.storage", DISPATCH_QUEUE_SERIAL); }); return q; }/' "$work/PhoneMic.c"
perl -0pi -e 's/gPlugIn_Host->WriteToStorage\(gPlugIn_Host, CFSTR\("box acquired"\), gBox_Acquired \? kCFBooleanTrue : kCFBooleanFalse\);/{ CFBooleanRef phoneMicValue = gBox_Acquired ? kCFBooleanTrue : kCFBooleanFalse; dispatch_async(phoneMicStorageQueue(), ^{ gPlugIn_Host->WriteToStorage(gPlugIn_Host, CFSTR("box acquired"), phoneMicValue); }); }/' "$work/PhoneMic.c"
grep -q 'static dispatch_queue_t phoneMicStorageQueue(void)' "$work/PhoneMic.c" \
  && grep -q 'dispatch_async(phoneMicStorageQueue()' "$work/PhoneMic.c" \
  && ! grep -q 'WriteToStorage(gPlugIn_Host, CFSTR("box acquired"), gBox_Acquired' "$work/PhoneMic.c" \
  || { echo "patch failed: async box-acquired storage write" >&2; exit 1; }
# Remember the box name across a coreaudiod restart or reboot, so the box comes back with its real
# name ("Pixel 8a USB") and not the default. Stock BlackHole never writes the name, and its init reads
# it under the wrong key ("box acquired", copy-pasted from the acquired read above it; that value is a
# boolean, so the string check always fails). Read "box name" at init, and write it when it is set.
# The write is queued on the storage queue for the same deadlock reason as the acquired write, under
# the lock so it keeps the order of the sets; the string is retained for the block and released in it.
perl -0pi -e 's/(initialize the box name from the settings\s*\n\s*gPlugIn_Host->CopyFromStorage\(gPlugIn_Host, CFSTR\()"box acquired"/$1"box name"/' "$work/PhoneMic.c"
perl -0pi -e 's/(gBox_Name = \*theNewName;)/$1\n\t\t\t\tif(gBox_Name != NULL) { CFStringRef phoneMicName = (CFStringRef)CFRetain(gBox_Name); dispatch_async(phoneMicStorageQueue(), ^{ gPlugIn_Host->WriteToStorage(gPlugIn_Host, CFSTR("box name"), phoneMicName); CFRelease(phoneMicName); }); }/' "$work/PhoneMic.c"
grep -A1 'initialize the box name from the settings' "$work/PhoneMic.c" | grep -q 'CopyFromStorage(gPlugIn_Host, CFSTR("box name")' \
  || { echo "patch failed: read box name from storage" >&2; exit 1; }
grep -q 'WriteToStorage(gPlugIn_Host, CFSTR("box name"), phoneMicName)' "$work/PhoneMic.c" \
  || { echo "patch failed: queued box name storage write" >&2; exit 1; }
# Same hazard for the change notification BlackHole_SetPropertyData sends at its end (every hide, show
# and rename): with the storage write queued, the next hang (2026-12-07 02:53) had the driver service
# blocked in Host_Interface::properties_changed under BlackHole_SetPropertyData. Queued the same way;
# the addresses are copied because a block cannot capture the array.
perl -0pi -e 's/gPlugIn_Host->PropertiesChanged\(gPlugIn_Host, inObjectID, theNumberPropertiesChanged, theChangedAddresses\);/{ static dispatch_queue_t phoneMicNotifyQueue; static dispatch_once_t phoneMicNotifyOnce; dispatch_once(&phoneMicNotifyOnce, ^{ phoneMicNotifyQueue = dispatch_queue_create("net.aioue.phonemic.notify", DISPATCH_QUEUE_SERIAL); }); AudioObjectID phoneMicObject = inObjectID; UInt32 phoneMicCount = theNumberPropertiesChanged > 2 ? 2 : theNumberPropertiesChanged; AudioObjectPropertyAddress phoneMicA0 = theChangedAddresses[0]; AudioObjectPropertyAddress phoneMicA1 = theChangedAddresses[phoneMicCount > 1 ? 1 : 0]; dispatch_async(phoneMicNotifyQueue, ^{ AudioObjectPropertyAddress phoneMicAddresses[2] = { phoneMicA0, phoneMicA1 }; gPlugIn_Host->PropertiesChanged(gPlugIn_Host, phoneMicObject, phoneMicCount, phoneMicAddresses); }); }/' "$work/PhoneMic.c"
grep -q 'dispatch_async(phoneMicNotifyQueue' "$work/PhoneMic.c" \
  && ! grep -q 'PropertiesChanged(gPlugIn_Host, inObjectID, theNumberPropertiesChanged, theChangedAddresses)' "$work/PhoneMic.c" \
  || { echo "patch failed: async set-property notification" >&2; exit 1; }

bundle="$out/PhoneMic$slot.driver"
rm -rf "$bundle"
mkdir -p "$bundle/Contents/MacOS"
# Defines mirror BlackHole's own customisation switches (see the #ifndef block in BlackHole.c).
clang -bundle -O2 -arch arm64 -arch x86_64 -mmacosx-version-min=12.0 -fvisibility=default \
  -DkDriver_Name="\"PhoneMic$slot\"" \
  -DkPlugIn_BundleID="\"net.aioue.phonemic.driver$slot\"" \
  -DkHas_Driver_Name_Format=false \
  -DkDevice_Name="\"Phone Mic $slot\"" \
  -DkDevice2_Name="\"Phone Mic feed $slot\"" \
  -DkDevice_HasInput=true -DkDevice_HasOutput=false \
  -DkDevice2_HasInput=false -DkDevice2_HasOutput=true -DkDevice2_IsHidden=true \
  -DkBox_Aquired=false \
  -DkManufacturer_Name="\"${PHONEMIC_MANUFACTURER:-Phone Mic}\"" \
  -framework CoreAudio -framework CoreFoundation -framework Accelerate \
  -o "$bundle/Contents/MacOS/PhoneMic$slot" "$work/PhoneMic.c"
# Own factory UUID ($factory), so it never collides with BlackHole 2ch's or another slot's.
cat > "$bundle/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key><string>English</string>
	<key>CFBundleExecutable</key><string>PhoneMic$slot</string>
	<key>CFBundleIdentifier</key><string>net.aioue.phonemic.driver$slot</string>
	<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
	<key>CFBundleName</key><string>PhoneMic$slot</string>
	<key>CFBundlePackageType</key><string>BNDL</string>
	<key>CFBundleShortVersionString</key><string>1.0</string>
	<key>CFBundleVersion</key><string>1</string>
	<key>CFPlugInFactories</key>
	<dict><key>$factory</key><string>BlackHole_Create</string></dict>
	<key>CFPlugInTypes</key>
	<dict><key>443ABAB8-E7B3-491A-B985-BEB9187030DB</key><array><string>$factory</string></array></dict>
</dict>
</plist>
PLIST
codesign --force --sign - "$bundle" >/dev/null
echo "$bundle"
