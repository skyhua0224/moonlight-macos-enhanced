#!/bin/sh
# Builds and runs the Steam Controller report test with a plain C compiler.
set -e
dir=$(cd "$(dirname "$0")" && pwd)
out=${TMPDIR:-/tmp}/steam-hid-layout-test.$$
${CC:-cc} -std=c11 -Wall -Wextra -Werror -O1 -o "$out" "$dir/test_steam_hid_layout.c" -lm
"$out"
rm -f "$out"
grep -Fq 'if await steam_is_controller(client.vendorID, client.productID) { return false }' "$dir/../../Limelight/Input/CoreHIDMouseDriver.swift"
