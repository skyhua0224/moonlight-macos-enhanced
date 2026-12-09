#!/bin/sh
# Builds the real Limelight/Network/WakeOnLanManager.m (and Utils.m) with a stub TemporaryHost and a resolver that
# stalls on names, then measures from the Wake click to the first packet for the address forms the app stores.
# Usage: sh tests/wake-on-lan/run.sh [dir containing a WakeOnLanManager.m to test instead, e.g. a baseline copy]
set -e
dir=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$dir/../.." && pwd)
src=${1:-$root/Limelight/Network}
out=${TMPDIR:-/tmp}/wake-on-lan-test.$$
mkdir -p "$out"
xcrun clang -dynamiclib -o "$out/libslowdns.dylib" "$dir/stubs/slowdns.c"
xcrun clang -fobjc-arc -Wall -Wno-objc-method-access -include "$dir/stubs/prefix.h" -I "$dir/stubs" -I "$src" \
  -I "$root/Limelight/Utility" -framework Foundation -framework CFNetwork -framework SystemConfiguration -o "$out/wake" \
  "$src/WakeOnLanManager.m" "$root/Limelight/Utility/Utils.m" "$dir/stubs/stubs.m" "$dir/main.m"
status=0
SLOWDNS_MS=${SLOWDNS_MS:-3000} DYLD_INSERT_LIBRARIES="$out/libslowdns.dylib" "$out/wake" || status=$?
rm -rf "$out"
exit $status
