#!/bin/sh
set -eu
cd "$(dirname "$0")/../../.."
dir=apps/CrispMenuBar
mkdir -p "$dir/.build"
swiftc -warnings-as-errors -parse-as-library -module-cache-path /tmp/crisp-swift-cache \
    -target arm64-apple-macosx14.2 "$dir/Sources/AudioMonitor.swift" \
    "$dir/Sources/AudioSettings.swift" "$dir/Sources/Telemetry.swift" \
    "$dir/Sources/ModelManager.swift" \
    "$dir/Tests/Routing.swift" -o "$dir/.build/test-routing"
"$dir/.build/test-routing"
