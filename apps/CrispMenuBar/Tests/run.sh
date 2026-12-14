#!/bin/sh
set -eu
cd "$(dirname "$0")/../../.."
dir=apps/CrispMenuBar
cache="$dir/.build/swift-cache"
mkdir -p "$dir/.build" "$cache"
swiftc -warnings-as-errors -parse-as-library -module-cache-path "$cache" \
    -target arm64-apple-macosx14.2 -framework AudioToolbox -framework Accelerate -framework AVFoundation \
    -D CRISP_TESTS "$dir"/Sources/*.swift \
    "$dir/Tests/Routing.swift" -o "$dir/.build/test-routing"
# Exercise the real bundle layout outside the checkout with no Python or developer overrides.
[ -x Crisp.app/Contents/Helpers/crisp-df-native ] || "$dir/build.sh"
swiftc -O -warnings-as-errors -parse-as-library -module-cache-path "$cache" \
    -target arm64-apple-macosx14.2 -framework AudioToolbox -framework AVFoundation \
    "$dir/Sources/FileCleaner.swift" "$dir/Tests/FileCleanerTests.swift" -o "$dir/.build/test-file-cleaner"
"$dir/.build/test-file-cleaner" "$@"
scratch=$(mktemp -d "${CRISP_TEST_TMPDIR:-/private/tmp}/crisp-test.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
app="$scratch/Test Crisp.app"
ditto Crisp.app "$app"
plutil -remove CrispRepoRoot "$app/Contents/Info.plist" 2>/dev/null || true
cp "$dir/.build/test-routing" "$app/Contents/MacOS/Crisp"
env -i PATH=/usr/bin:/bin HOME="$scratch" TMPDIR="$scratch" CRISP_TEST_VIRTUAL_IO="${CRISP_TEST_VIRTUAL_IO:-0}" "$app/Contents/MacOS/Crisp"
