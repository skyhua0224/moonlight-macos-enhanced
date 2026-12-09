#!/bin/sh
# Compiles the real DebugLogParser.swift against a small stand-in for the logger types and checks which
# category the stream-end "Input summary" line lands in (#87: it must be Input, not Stream).
set -e
dir=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$dir/../.." && pwd)
out=${TMPDIR:-/tmp}/log-category-test.$$
xcrun swiftc -o "$out" "$root/Limelight/macOS/ViewControllers/DebugLogParser.swift" "$dir/stub.swift" "$dir/main.swift"
"$out"
status=$?
rm -f "$out"
exit $status
