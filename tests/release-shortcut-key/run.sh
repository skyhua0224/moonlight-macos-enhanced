#!/bin/sh
# Release mouse capture accepts modifiers alone (the default, unchanged) or two modifiers plus a regular key, and offers
# official Moonlight's Control+Option+Shift+Z as a preset (#131). Compiles the production shortcut model
# (Limelight/macOS/ViewControllers/SettingsShortcuts.swift) with a test main; needs the Swift toolchain on macOS.
set -e
dir=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$dir/../.." && pwd)
out=${TMPDIR:-/tmp}/release-shortcut-key-test.$$
mkdir -p "$out"
swiftc -module-cache-path "$out/cache" -o "$out/test" \
    "$root/Limelight/macOS/ViewControllers/SettingsShortcuts.swift" "$dir/main.swift"
status=0
"$out/test" || status=$?
# What the stream window does with the chord on the key down.
python3 "$dir/route.py" || status=$?
rm -rf "$out"
exit $status
