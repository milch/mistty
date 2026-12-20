#!/bin/bash
set -euo pipefail
kit=vendor/ghostty/macos/GhosttyKit.xcframework/macos-$(uname -m)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
lib="$kit/libghostty-internal.a"
nm -gU "$lib" > "$tmp/symbols"
for symbol in ghostty_surface_new_remote ghostty_surface_new_remote_ready ghostty_surface_remote_history ghostty_surface_remote_feed ghostty_surface_remote_resize; do
  grep -q " _$symbol$" "$tmp/symbols" || { echo "error: missing $symbol"; exit 1; }
done
swift build --product misttyd
swiftc -swift-version 6 -I "$kit/Headers" -framework Carbon -lc++ "$lib" \
  Mistty/Daemon/NativeRemoteSurface.swift Tests/Daemon/SurfaceProbe.swift -o "$tmp/probe"
testRemoteSurface() {
  local spawn_count user_writes automatic_replies geometry_requests
  local chunks
  chunks=$(printf 'restored\033[?1004h%b' "$2" | base64)
  printf '{"chunks":["%s"],"snapshot":true}\n' "$chunks" |
    .build/debug/misttyd --probe | HOME="$tmp" XDG_STATE_HOME="$tmp" "$tmp/probe" "$tmp/spawned" "$1" > "$tmp/counts"
  read -r user_writes automatic_replies geometry_requests < "$tmp/counts"
  spawn_count=$(find "$tmp" -name spawned | wc -l | tr -d ' ')
  test "$spawn_count" = 0 && \
    test "$user_writes" = 1 && \
    test "$automatic_replies" = 0 && \
    test "$geometry_requests" = 1
}
testRemoteSurface utf8 '\342\202'
testRemoteSurface osc '\033]2;unfinished'
testRemoteSurface osc52 '\033]52;c;QUJD'
echo 'PASS testRemoteSurface'
