#!/bin/sh
# The key events the system shortcut tap takes: Command and Control chords, function keys, Option+Space and the user's
# pass-through keys, with Force Quit and Lock Screen always left to macOS, and the pass-through list rules (#145). Builds the production
# MLSystemShortcutCapture.m with a stub Logger header and a stub MLSystemGestureBlocker, and checks real CGEvents. macOS only; needs
# no permission and posts nothing.
set -e
dir=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$dir/../.." && pwd)
out=${TMPDIR:-/tmp}/system-shortcut-capture-test.$$
mkdir -p "$out/stubs"
cat > "$out/stubs/Logger.h" <<'STUB'
#import <Foundation/Foundation.h>
#define LOG_I 0
#define LOG_W 1
#define Log(level, ...) ((void)0)
STUB
${CC:-clang} -fobjc-arc -Wall -Werror -Wno-unused-function -I "$out/stubs" -I "$root/Limelight/Input" \
    -framework Cocoa -framework ApplicationServices -framework Carbon \
    -o "$out/test" "$dir/test_capture.m"
status=0
"$out/test" || status=$?
# The pass-through list rules of the shortcut model (Settings > Keyboard & Mouse).
mkdir "$out/swift"
swiftc -module-cache-path "$out/cache" -o "$out/swift/test" \
    "$root/Limelight/macOS/ViewControllers/SettingsShortcuts.swift" "$dir/swift/main.swift"
"$out/swift/test" || status=$?
rm -rf "$out"
exit $status
