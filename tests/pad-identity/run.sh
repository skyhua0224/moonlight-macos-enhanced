#!/bin/sh
# Builds and runs the pad identity test with a plain C compiler.
set -e
dir=$(cd "$(dirname "$0")" && pwd)
out=${TMPDIR:-/tmp}/pad-identity-test.$$
${CC:-cc} -std=c11 -Wall -Wextra -Werror -O1 -o "$out" "$dir/test_pad_identity.c"
"$out"
rm -f "$out"
