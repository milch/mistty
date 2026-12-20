#!/bin/bash
set -eu

testPrivateBuild() {
    test ! -L vendor/ghostty/macos/GhosttyKit.xcframework && \
      test ! -L vendor/ghostty/zig-out/share && \
      test ! -L vendor/ghostty/zig-out/lib/ghostty-vt.xcframework && \
      test -d vendor/ghostty/zig-out/lib/ghostty-vt.xcframework && \
      test "$(.build/debug/misttyd --check-vt)" = VT_OK
}

testPrivateBuild
bash Tests/Daemon/build-cache.sh
echo PASS
