#!/bin/sh
# Builds and runs the Xbox HID layout test with a plain C compiler.
set -e
dir=$(cd "$(dirname "$0")" && pwd)
out=${TMPDIR:-/tmp}/xbox-hid-layout-test.$$
${CC:-cc} -std=c11 -Wall -Wextra -Werror -O1 -o "$out" "$dir/test_xbox_hid_layout.c" -lm
"$out"
rm -f "$out"
