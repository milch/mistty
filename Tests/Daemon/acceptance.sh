#!/bin/bash
set -euo pipefail

testBundledWorkspace() {
  test "$original_jobs" = "$reattached_jobs" && \
    test "$new_hook_events" = 1 && \
    test "$orphaned_jobs" = 0 && \
    test "$unexpected_relaunches" = 0
}

if [[ ${1:-} == --negative-control ]]; then
  original_jobs=$$
  reattached_jobs=$((original_jobs + 1))
  new_hook_events=1
  orphaned_jobs=0
  unexpected_relaunches=0
  testBundledWorkspace || { echo 'error: fixture PID changed' >&2; exit 1; }
  exit 0
fi

if [[ $# -gt 1 || ( $# == 1 && $1 != --headless ) ]]; then
  echo "usage: $0 [--negative-control|--headless]" >&2
  exit 2
fi

checkBundle() {
  local app=$1 product binary
  codesign --verify --deep --strict "$app"
  local name
  name="$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist").misttyd"
  local plist="$app/Contents/Library/LaunchAgents/$name.plist"
  test "$(plutil -extract Label raw "$plist")" = "$name"
  test "$(plutil -extract BundleProgram raw "$plist")" = Contents/MacOS/mistty-agent
  for product in Mistty mistty-cli misttyd mistty-agent; do
    binary="$app/Contents/MacOS/$product"
    codesign --verify --strict "$binary"
    if [[ $app == build/Mistty.app ]]; then
      python3 -IB - "$binary" <<'CHECK'
from pathlib import Path
import subprocess
import sys

binary = Path(sys.argv[1])
symbols = subprocess.check_output(["nm", binary])
image = binary.read_bytes()
for marker in (b"MISTTY_FIXTURE_", b"--probe", b"--serve-fixture", b"--check-vt", b"--proof-root",
               b"delay-second-launch", b"accepted-agent-reports", b"--daemon-proof", b"ProofWindow", b"driveFixture", b"DaemonProfile", b"MisttyDaemon5Probe"):
    if marker in symbols or marker in image:
        sys.exit(f"error: {marker!r} in release {binary.name}")
CHECK
    fi
  done
  echo "PASS $app signatures"
}

checkWorkspace() {
  local result original_jobs reattached_jobs new_hook_events orphaned_jobs unexpected_relaunches
  result=$(python3 -IB Tests/Daemon/acceptance.py "$@")
  read -r original_jobs reattached_jobs new_hook_events orphaned_jobs unexpected_relaunches <<<"$result"
  testBundledWorkspace || { echo 'error: bundled workspace continuity failed' >&2; exit 1; }
  echo "PASS testBundledWorkspace $* jobs=$original_jobs hooks=$new_hook_events orphans=$orphaned_jobs relaunches=$unexpected_relaunches"
  python3 -IB Tests/Daemon/recovery.py "$@"
}

checkBundle build/Mistty-dev.app
checkWorkspace --headless
if [[ $# == 0 ]]; then
  checkBundle build/Mistty.app
  checkWorkspace
  python3 -IB Tests/Daemon/launch.py
  bash Tests/Daemon/continuity.sh
  bash Tests/Daemon/upgrade.sh
fi
echo "PASS daemon acceptance $*"
