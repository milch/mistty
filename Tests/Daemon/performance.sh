#!/usr/bin/env bash
set -euo pipefail

just _ghostty-build-inputs | cmp - vendor/ghostty/zig-out/.mistty-build
build=.build/daemon-profile
swift build -c release --scratch-path "$build" -Xswiftc -DMISTTY_PROFILE --disable-automatic-resolution
root=$(mktemp -d /private/tmp/mistty-profile.XXXXXXXX)
trap 'rm -rf "$root"' EXIT
app="$root/Mistty-dev.app"
bin="$app/Contents/MacOS"
mkdir -p "$bin" "$app/Contents/Resources"
cp "$build/release/Mistty" "$build/release/misttyd" "$bin/"
cp "$build/release/MisttyCLI" "$bin/mistty-cli"
cp Mistty/Resources/Info.plist "$app/Contents/"
cp Mistty/Resources/Fonts/SymbolsNerdFontMono-Regular.ttf "$app/Contents/Resources/"
just _copy-ghostty-resources "$app"
just _copy-integrations "$app"
python3 -IB Tests/Daemon/performance.py "$app"
