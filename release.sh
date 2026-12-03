#!/bin/bash
# Builds a universal Islet.app and the release files:
#   build/Islet.dmg          for people downloading it (open it, drag Islet onto Applications)
#   build/Islet.zip + .sig   for the auto-updater; signed with the key in ~/.config/islet/update-key
#
# Make the key once with:  build/Islet.app/Contents/MacOS/Islet --make-update-key ~/.config/islet
# and put the printed public key in Info.plist (IsletUpdateKey). Keep a backup of the key: without it,
# installed copies can't update themselves any more.
set -euo pipefail
cd "$(dirname "$0")"

KEY="${ISLET_UPDATE_KEY:-$HOME/.config/islet/update-key}"

./build.sh universal

WORK="$(mktemp -d)"
trap 'hdiutil detach "$WORK/mnt" -quiet 2>/dev/null || true; rm -rf "$WORK"' EXIT

# A clean copy without Finder/iCloud attributes, checked the same way macOS checks it.
ditto --norsrc --noextattr --noqtn build/Islet.app "$WORK/clean/Islet.app"
xattr -cr "$WORK/clean/Islet.app"
codesign --verify --strict "$WORK/clean/Islet.app"

# The DMG. Writable image first, so the disk can get a custom icon.
hdiutil create -size 40m -fs HFS+ -volname "Islet" -ov "$WORK/rw.dmg" >/dev/null
mkdir "$WORK/mnt"
hdiutil attach "$WORK/rw.dmg" -nobrowse -noautoopen -mountpoint "$WORK/mnt" >/dev/null
ditto "$WORK/clean/Islet.app" "$WORK/mnt/Islet.app"
ln -s /Applications "$WORK/mnt/Applications"
cp Assets/AppIcon.icns "$WORK/mnt/.VolumeIcon.icns"
SetFile -a C "$WORK/mnt"
SetFile -a V "$WORK/mnt/.VolumeIcon.icns"
hdiutil detach "$WORK/mnt" -quiet
rm -f build/Islet.dmg
hdiutil convert "$WORK/rw.dmg" -format UDZO -imagekey zlib-level=9 -o build/Islet.dmg >/dev/null
echo "Built build/Islet.dmg ($(du -h build/Islet.dmg | cut -f1))"

# The update package and its signature.
rm -f build/Islet.zip build/Islet.zip.sig
ditto -c -k --norsrc --noextattr --keepParent "$WORK/clean/Islet.app" build/Islet.zip
if [ -f "$KEY" ]; then
  build/Islet.app/Contents/MacOS/Islet --sign-update build/Islet.zip "$KEY" > build/Islet.zip.sig
  echo "Built build/Islet.zip + Islet.zip.sig (signed)"
else
  echo "warning: no update key at $KEY, so this release can't be installed by the auto-updater" >&2
fi
