#!/usr/bin/env bash
set -euo pipefail

testReattachAfterForcedQuit() {
  local result before_pid before_tty after_pid after_tty missing duplicates replies
  result=$(python3 -IB Tests/Daemon/continuity.py "$@") || return 1
  read -r before_pid before_tty after_pid after_tty missing duplicates replies <<<"$result"
  test "$before_pid:$before_tty" = "$after_pid:$after_tty" && \
    test "$missing" = 0 && \
    test "$duplicates" = 0 && \
    test "$replies" = 1
}

if ! testReattachAfterForcedQuit "$@"; then
  echo "error: continuity check failed" >&2
  exit 1
fi
echo "PASS testReattachAfterForcedQuit"
