# Mistty — macOS terminal emulator built on libghostty

# Default recipe
default: build

# Re-render app icons from assets/AppIcon.svg.
# Produces both the base icon and a "DEV" variant (orange bottom banner)
# so debug builds are visually distinguishable from release in the Dock.
# Requires: magick (nix devshell), iconutil (macOS).
icon:
    #!/usr/bin/env bash
    set -euo pipefail
    SVG="assets/AppIcon.svg"
    OUT="Mistty/Resources/AppIcon.icns"
    OUT_DEV="Mistty/Resources/AppIcon-dev.icns"
    ICONSET="build/AppIcon.iconset"
    ICONSET_DEV="build/AppIcon-dev.iconset"
    rm -rf "$ICONSET" "$ICONSET_DEV"
    mkdir -p "$ICONSET" "$ICONSET_DEV"
    for spec in 16:icon_16x16.png 32:icon_16x16@2x.png 32:icon_32x32.png 64:icon_32x32@2x.png \
                128:icon_128x128.png 256:icon_128x128@2x.png 256:icon_256x256.png \
                512:icon_256x256@2x.png 512:icon_512x512.png 1024:icon_512x512@2x.png; do
      size=${spec%%:*}; name=${spec##*:}
      magick -background none "$SVG" -resize ${size}x${size} "$ICONSET/$name"
      # DEV variant: overlay an orange banner with white "DEV" text across the
      # bottom fifth. Text is illegible below ~32px but the orange still reads
      # as "not the release build" at small sizes.
      banner_h=$(awk "BEGIN {print int($size * 0.22)}")
      font_pt=$(awk "BEGIN {print int($size * 0.18)}")
      # Composite the banner on the base, then re-clip the result's alpha to
      # the base's alpha so the banner follows the bezel's rounded corners
      # instead of poking out to the square canvas edges.
      magick "$ICONSET/$name" \
        \( -size ${size}x${banner_h} -background "rgba(255,149,0,0.92)" \
           -gravity center -fill white -pointsize $font_pt \
           -font "/Library/Fonts/SF-Mono-Heavy.otf" label:DEV \) \
        -gravity south -compose Over -composite \
        \( "$ICONSET/$name" -alpha extract \) \
        -compose CopyOpacity -composite \
        "$ICONSET_DEV/$name"
    done
    iconutil -c icns "$ICONSET" -o "$OUT"
    iconutil -c icns "$ICONSET_DEV" -o "$OUT_DEV"
    echo "Icons: $OUT + $OUT_DEV"

# Set Info.plist's version to a literal X.Y.Z and commit. Does NOT
# create a git tag — use this when reconciling plist drift against
# tags that already exist (e.g. `just set-version 0.8.2` after the
# repo's been tagged that way for a while). For a normal release
# bump, use `just bump [major|minor|patch]` instead.
set-version version:
    #!/usr/bin/env bash
    set -euo pipefail
    if ! [[ "{{version}}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      echo "error: version must be in MAJOR.MINOR.PATCH form (got '{{version}}')" >&2
      exit 1
    fi
    PLIST="Mistty/Resources/Info.plist"
    # Block on tracked-file changes only — ignore untracked (`??`) and
    # submodule status (either pointer-moved or internally dirty;
    # unrelated to the version bump).
    dirty=$(git status --porcelain --ignore-submodules | awk -v keep="$PLIST" '$1 != "??" && $2 != keep')
    if [ -n "$dirty" ]; then
      echo "error: working tree has uncommitted changes outside of $PLIST:" >&2
      echo "$dirty" >&2
      exit 1
    fi
    plutil -replace CFBundleShortVersionString -string "{{version}}" "$PLIST"
    plutil -replace CFBundleVersion -string "{{version}}" "$PLIST"
    # SwiftPM doesn't watch `-Xlinker -sectcreate` source files for
    # changes, so deleting the linked binaries forces a relink on the
    # next build — without this, the embedded `__TEXT,__info_plist`
    # section in `.build/{debug,release}/{Mistty,MisttyCLI}` keeps
    # the *old* version even after this commit lands.
    rm -f .build/debug/Mistty .build/debug/MisttyCLI
    rm -f .build/release/Mistty .build/release/MisttyCLI
    git add "$PLIST"
    git commit -m "release: sync Info.plist to v{{version}}"
    echo "Set Info.plist to {{version}} (no tag created)"

# Bump the version in Mistty/Resources/Info.plist (both
# CFBundleShortVersionString and CFBundleVersion), commit the change, and
# create an annotated git tag `v<new>`. Refuses to run if the working tree
# has uncommitted changes outside of Info.plist itself, so the tag points
# at a clean release commit. Does NOT push — that's the human's call.
bump component:
    #!/usr/bin/env bash
    set -euo pipefail
    case "{{component}}" in
      major|minor|patch) ;;
      *) echo "usage: just bump [major|minor|patch]" >&2; exit 2 ;;
    esac
    PLIST="Mistty/Resources/Info.plist"
    # Refuse to run with unrelated uncommitted changes — otherwise the
    # release commit would sweep them in.
    # Block on tracked-file changes only — ignore untracked (`??`) and
    # submodule status (either pointer-moved or internally dirty;
    # unrelated to the version bump).
    dirty=$(git status --porcelain --ignore-submodules | awk -v keep="$PLIST" '$1 != "??" && $2 != keep')
    if [ -n "$dirty" ]; then
      echo "error: working tree has uncommitted changes outside of $PLIST:" >&2
      echo "$dirty" >&2
      exit 1
    fi
    current=$(plutil -extract CFBundleShortVersionString raw "$PLIST")
    if ! [[ "$current" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      echo "error: current version '$current' is not in MAJOR.MINOR.PATCH form" >&2
      exit 1
    fi
    IFS='.' read -r major minor patch <<<"$current"
    case "{{component}}" in
      major) major=$((major + 1)); minor=0; patch=0 ;;
      minor) minor=$((minor + 1)); patch=0 ;;
      patch) patch=$((patch + 1)) ;;
    esac
    new="${major}.${minor}.${patch}"
    if git rev-parse "v$new" >/dev/null 2>&1; then
      echo "error: tag v$new already exists" >&2
      exit 1
    fi
    plutil -replace CFBundleShortVersionString -string "$new" "$PLIST"
    plutil -replace CFBundleVersion -string "$new" "$PLIST"
    # See `set-version` for why this rm is necessary — SwiftPM doesn't
    # track `-Xlinker -sectcreate` inputs, so without it the embedded
    # plist in the linked binaries stays at the old version.
    rm -f .build/debug/Mistty .build/debug/MisttyCLI
    rm -f .build/release/Mistty .build/release/MisttyCLI
    git add "$PLIST"
    git commit -m "release: v$new"
    git tag -a "v$new" -m "v$new"
    echo "Bumped $current -> $new and tagged v$new"
    echo "(push with: git push && git push --tags)"

# Build the app (debug)
build:
    swift build

# Build the app (release)
build-release: build-daemon-libs
    swift build -c release

_bundle-agent app:
    #!/usr/bin/env bash
    set -euo pipefail
    contents="{{app}}/Contents"
    name="$(plutil -extract CFBundleIdentifier raw "$contents/Info.plist").misttyd"
    mkdir -p "$contents/Library/LaunchAgents"
    sed "s/@NAME@/$name/g" Packaging/LaunchAgent.plist.in > "$contents/Library/LaunchAgents/$name.plist"
    xcrun clang -Os -mmacosx-version-min=14.0 Packaging/mistty-agent.c -o "$contents/MacOS/mistty-agent"
    codesign -s - -f -i "$name.agent" "$contents/MacOS/mistty-agent"
    codesign -s - -f -i "$name" "$contents/MacOS/misttyd"

# Package as .app bundle (debug)
bundle: build
    #!/usr/bin/env bash
    set -euo pipefail
    APP="build/Mistty-dev.app"
    rm -rf "$APP"
    mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
    cp .build/debug/Mistty "$APP/Contents/MacOS/Mistty"
    swift build -c debug --product MisttyCLI
    swift build -c debug --product misttyd
    cp .build/debug/misttyd "$APP/Contents/MacOS/misttyd"
    cp .build/debug/MisttyCLI "$APP/Contents/MacOS/mistty-cli"
    cp Mistty/Resources/Fonts/SymbolsNerdFontMono-Regular.ttf "$APP/Contents/Resources/"
    cp Mistty/Resources/Info.plist "$APP/Contents/"
    # Override the bundle identifier so dev and release don't share
    # AppKit's saved-state directory (~/Library/Saved Application
    # State/<bundleID>.savedState/) or NSUserDefaults storage. Without
    # this, running dev while release's state is on disk silently
    # clobbers it on dev's quit.
    plutil -replace CFBundleIdentifier -string com.mistty.app.dev "$APP/Contents/Info.plist"
    # Prefer the dev-variant icon so the Dock/Finder distinguishes dev from
    # release at a glance. Falls back to the base icon if the dev variant
    # hasn't been generated yet (first-time build before `just icon`).
    if [ -f Mistty/Resources/AppIcon-dev.icns ]; then
      cp Mistty/Resources/AppIcon-dev.icns "$APP/Contents/Resources/AppIcon.icns"
    else
      cp Mistty/Resources/AppIcon.icns "$APP/Contents/Resources/"
    fi
    just _bundle-agent "$APP"
    just _copy-ghostty-resources "$APP"
    just _copy-integrations "$APP"
    # Sign the dev build with `com.apple.security.get-task-allow` so Xcode's
    # Memory Graph Debugger / sample / leaks etc. can attach via task_for_pid.
    # Release builds do NOT get this entitlement (see `bundle-release`).
    codesign -s - -f --entitlements Mistty-dev.entitlements "$APP"
    echo "Bundled: $APP"

daemon-profile:
    bash Tests/Daemon/performance.sh

daemon-acceptance: bundle bundle-release
    bash Tests/Daemon/acceptance.sh

daemon-proof: bundle
    bash Tests/Daemon/continuity.sh

# Package as .app bundle (release)
bundle-release: build-release
    #!/usr/bin/env bash
    set -euo pipefail
    APP="build/Mistty.app"
    rm -rf "$APP"
    mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
    cp .build/release/Mistty "$APP/Contents/MacOS/Mistty"
    swift build -c release --product MisttyCLI
    swift build -c release --product misttyd
    cp .build/release/misttyd "$APP/Contents/MacOS/misttyd"
    cp .build/release/MisttyCLI "$APP/Contents/MacOS/mistty-cli"
    cp Mistty/Resources/Fonts/SymbolsNerdFontMono-Regular.ttf "$APP/Contents/Resources/"
    cp Mistty/Resources/Info.plist "$APP/Contents/"
    cp Mistty/Resources/AppIcon.icns "$APP/Contents/Resources/"
    just _bundle-agent "$APP"
    just _copy-ghostty-resources "$APP"
    just _copy-integrations "$APP"
    codesign -s - -f "$APP"
    echo "Bundled: $APP"

[private]
_copy-integrations app:
    #!/bin/bash
    set -euo pipefail
    resources="{{app}}/Contents/Resources"
    cp -pR Integrations/. "$resources/"
    for agent in claude codex; do
      mkdir -p "$resources/shims/$agent"
      ln -s "../../bin/$agent" "$resources/shims/$agent/$agent"
    done
    zshenv="$resources/ghostty/shell-integration/zsh/.zshenv"
    fishconf="$resources/ghostty/shell-integration/fish/vendor_conf.d/ghostty-shell-integration.fish"
    if [ -f "$zshenv" ]; then
      cat > "$zshenv.new" <<'EOF'
    if [[ -n "${MISTTY_SHIM_PATH-}" ]]; then
      __mistty_restore_shim_path() {
        emulate -L zsh
        local directory
        local -a shims remaining
        shims=("${(@s.:.)MISTTY_SHIM_PATH}")
        for directory in "${path[@]}"; do
          (( ${shims[(Ie)$directory]} )) || remaining+=("$directory")
        done
        path=("${shims[@]}" "${remaining[@]}")
        unset MISTTY_SHIM_PATH
        if [[ -o interactive ]]; then
          add-zsh-hook -d precmd __mistty_restore_shim_path
        fi
        unfunction __mistty_restore_shim_path
      }
      if [[ -o interactive ]]; then
        autoload -Uz add-zsh-hook
        add-zsh-hook precmd __mistty_restore_shim_path
      else
        __mistty_restore_shim_path
      fi
    fi
    EOF
      cat "$zshenv" >> "$zshenv.new"
      mv "$zshenv.new" "$zshenv"
    fi
    if [ -f "$fishconf" ]; then
      cat > "$fishconf.new" <<'EOF'
    if status is-interactive; and test -n "$MISTTY_SHIM_PATH"; and not functions -q __mistty_restore_shim_path
      function __mistty_restore_shim_path --on-event fish_prompt
        set -l shims (string split : -- "$MISTTY_SHIM_PATH")
        set -l remaining
        for directory in $PATH
          if not contains -- "$directory" $shims
            set -a remaining "$directory"
          end
        end
        set -gx PATH $shims $remaining
        set -eg MISTTY_SHIM_PATH
        functions -e __mistty_restore_shim_path
      end
    end
    EOF
      cat "$fishconf" >> "$fishconf.new"
      mv "$fishconf.new" "$fishconf"
    fi

# Copy libghostty's bundled resources (themes, shell-integration, terminfo)
# into the target `.app/Contents/Resources/`. Without this, a UI-launched
# Mistty has no `GHOSTTY_RESOURCES_DIR` inherited from a parent terminal and
# ghostty's sentinel climb (`Contents/Resources/terminfo/78/xterm-ghostty`)
# fails — so themes silently fall back to defaults and spawned shells get
# `TERM=xterm-256color` instead of `xterm-ghostty`. CLI launches from within
# Ghostty accidentally "worked" because they inherited the parent's env.
#
# Resolves the source against the main worktree so secondary worktrees that
# don't rebuild libghostty themselves (see `setup-worktree`) still find the
# files next to the shared xcframework.
[private]
_copy-ghostty-resources app:
    #!/usr/bin/env bash
    set -euo pipefail
    SHARE="vendor/ghostty/zig-out/share"
    if [ ! -d "$SHARE/ghostty" ] || [ ! -d "$SHARE/terminfo" ]; then
      MAIN_WT=$(git worktree list --porcelain | awk '/^worktree / {print $2; exit}')
      if [ -n "$MAIN_WT" ] && [ -d "$MAIN_WT/$SHARE/ghostty" ]; then
        SHARE="$MAIN_WT/$SHARE"
      else
        echo "Error: $SHARE/{ghostty,terminfo} missing. Run 'just build-libghostty' first." >&2
        exit 1
      fi
    fi
    cp -R "$SHARE/ghostty" "{{app}}/Contents/Resources/ghostty"
    cp -R "$SHARE/terminfo" "{{app}}/Contents/Resources/terminfo"

# Install to /Applications (debug)
install: bundle
    #!/usr/bin/env bash
    set -euo pipefail
    just _atomic-install build/Mistty-dev.app /Applications/Mistty-dev.app
    just _link-cli /Applications/Mistty-dev.app/Contents/MacOS/mistty-cli

# Install to /Applications (release)
install-release: bundle-release
    #!/usr/bin/env bash
    set -euo pipefail
    just _atomic-install build/Mistty.app /Applications/Mistty.app
    just _link-cli /Applications/Mistty.app/Contents/MacOS/mistty-cli

# Atomically swap a built `.app` into /Applications, surviving the
# common case where `just install[-release]` is invoked from a pane
# inside the very app being upgraded. Strategy:
#   1. cp the new bundle to `${dst}.new` while the live one is still
#      mounted — this is the heavy step.
#   2. If the destination is currently running, fork a detached helper
#      that polls until the running binary exits, then rm + mv the
#      staging bundle into place and relaunch. Without the detach the
#      shell hosting `just` dies along with the app it's quitting and
#      the rm/mv never runs.
#   3. If the destination isn't running, swap immediately.
gui_executable := '/Contents/MacOS/Mistty([[:space:]]|$)'

[private]
_gui-running app:
    @if pgrep -afq "^{{app}}{{gui_executable}}" 2>/dev/null; then echo running; else echo stopped; fi

[private]
_atomic-install src dst:
    #!/usr/bin/env bash
    set -euo pipefail
    DST="{{dst}}"
    SRC="{{src}}"
    NEW="${DST}.new"

    rm -rf "$NEW"
    cp -R "$SRC" "$NEW"

    if [[ $(just _gui-running "$DST") == running ]]; then
      # The helper has to survive the calling shell's death — when
      # `just install-release` is invoked from inside the running
      # Mistty, AppKit's quit teardown kills our process group along
      # with the host shell. macOS doesn't ship `setsid`, so we use
      # Perl's standard double-fork + setsid daemonize to put the
      # helper in its own session. Logs land in /tmp/mistty-install.log
      # for postmortem if anything goes wrong.
      HELPER=$(mktemp -t mistty-install)
      cat > "$HELPER" <<HELPER_EOF
    #!/bin/bash
    exec >> /tmp/mistty-install.log 2>&1
    echo "[\$(date)] helper started; waiting for $DST to exit"
    while pgrep -afq "^$DST{{gui_executable}}" 2>/dev/null; do
      sleep 0.1
    done
    sleep 0.5
    echo "[\$(date)] swapping bundles"
    rm -rf "$DST.old"
    [ -d "$DST" ] && mv "$DST" "$DST.old"
    mv "$NEW" "$DST"
    rm -rf "$DST.old"
    echo "[\$(date)] launching $DST"
    open "$DST"
    echo "[\$(date)] done"
    rm -f "$HELPER"
    HELPER_EOF
      chmod +x "$HELPER"
      /usr/bin/perl -e '
        use POSIX;
        exit if fork();
        POSIX::setsid();
        exit if fork();
        open STDIN, "<", "/dev/null";
        open STDOUT, ">>", "/tmp/mistty-install.log";
        open STDERR, ">&", \*STDOUT;
        exec "/bin/bash", $ARGV[0];
      ' "$HELPER"
      osascript -e "tell application \"$DST\" to quit" 2>/dev/null || true
      echo "$DST running — quitting; helper will swap and relaunch (log: /tmp/mistty-install.log)."
    else
      rm -rf "$DST"
      mv "$NEW" "$DST"
      echo "Installed: $DST"
    fi

# Symlink ~/.local/bin/mistty-cli -> the app's bundled binary. Keeps the CLI
# reachable from shells whose startup scripts reset PATH (nix-darwin's
# set-environment, path_helper, etc.) and strip ghostty's appended
# Contents/MacOS. User-writable dir — no sudo. Prints a PATH hint if
# ~/.local/bin isn't already on the caller's PATH, since shells vary on
# whether that dir is included by default.
[private]
_link-cli target name="mistty-cli":
    #!/usr/bin/env bash
    set -euo pipefail
    BIN="$HOME/.local/bin"
    LINK="$BIN/{{name}}"
    mkdir -p "$BIN"
    if [ "$(readlink "$LINK" 2>/dev/null)" != "{{target}}" ]; then
      ln -sfn "{{target}}" "$LINK"
      echo "Linked: $LINK -> {{target}}"
    fi
    case ":$PATH:" in
      *":$BIN:"*) ;;
      *) echo "Hint: $BIN is not on your PATH. Add it to your shell config to use '{{name}}' directly." >&2 ;;
    esac

# Run the app (debug). Optionally from a worktree at .worktrees/<name>.
run worktree="":
    #!/usr/bin/env bash
    set -euo pipefail
    APP=/Applications/Mistty-dev.app
    # If Mistty-dev is already running, install detaches a helper that
    # will swap + relaunch — racing with `open` here would either launch
    # the old bundle or fight the helper. Sample state BEFORE install so
    # we know which branch took.
    was_running=$(just _gui-running "$APP")
    if [ -z "{{worktree}}" ]; then
      just install
    else
      DIR=".worktrees/{{worktree}}"
      if [ ! -d "$DIR" ]; then
        echo "Worktree not found: $DIR" >&2
        exit 1
      fi
      (cd "$DIR" && just install)
    fi
    if [ "$was_running" = stopped ]; then
      open "$APP"
    fi

# Run the app (release). Optionally from a worktree at .worktrees/<name>.
run-release worktree="":
    #!/usr/bin/env bash
    set -euo pipefail
    APP=/Applications/Mistty.app
    was_running=$(just _gui-running "$APP")
    if [ -z "{{worktree}}" ]; then
      just install-release
    else
      DIR=".worktrees/{{worktree}}"
      if [ ! -d "$DIR" ]; then
        echo "Worktree not found: $DIR" >&2
        exit 1
      fi
      (cd "$DIR" && just install-release)
    fi
    if [ "$was_running" = stopped ]; then
      open "$APP"
    fi

# Run tests. Skips `*BenchmarkTests` suites — those run debug-slow, are
# high-variance, and the numbers don't reflect release performance.
# Use `just bench` for those.
test:
    swift test --skip Benchmark

# Run benchmarks in release config. Debug numbers are dominated by
# overflow checks / ARC traffic / no-inlining and don't reflect production
# performance, so always benchmark in release. Pass a filter to scope to
# one suite, e.g. `just bench SessionManagerViewModelBenchmarkTests`.
bench filter="Benchmark":
    swift test -c release --filter {{filter}}

# CLI alternative to Xcode's Memory Graph Debugger. Dumps every live
# MisttyPane / MisttyTab instance with its full retain tree (the same
# info the right-pane in Xcode shows when you click an instance).
# Requires the dev build, which is signed with `get-task-allow` so
# `task_for_pid` can attach. Pass `class=MisttyPane` (default) or
# any other Swift/ObjC class name.
memgraph class="MisttyPane":
    #!/usr/bin/env bash
    set -euo pipefail
    PID=$(pgrep -f Mistty-dev.app/Contents/MacOS/Mistty | head -1)
    if [ -z "$PID" ]; then
      echo "error: no Mistty-dev process found. Launch it first:" >&2
      echo "  open /Applications/Mistty-dev.app" >&2
      exit 1
    fi
    echo "Tracing live {{class}} instances in PID $PID..."
    echo "(use heap to find addresses, leaks --traceTree to walk retainers)"
    echo
    # `heap` prints one section per class. Grep for the class header and
    # the subsequent lines until the next blank.
    ADDRS=$(heap "$PID" 2>/dev/null \
      | awk -v cls="{{class}}" '
          /^[A-Za-z_].*<[0-9]+>$/ { in_section = ($0 ~ cls); next }
          in_section && /^0x[0-9a-f]+/ { print $1 }
          /^$/ { in_section = 0 }
        ')
    if [ -z "$ADDRS" ]; then
      echo "No live {{class}} instances found."
      exit 0
    fi
    COUNT=$(echo "$ADDRS" | wc -l | tr -d ' ')
    echo "Found $COUNT live {{class}} instance(s). Tracing each:"
    echo
    for addr in $ADDRS; do
      echo "============================================================"
      echo "  {{class}} @ $addr"
      echo "============================================================"
      leaks --traceTree="$addr" "$PID" 2>/dev/null || echo "(no trace available)"
      echo
    done

# Clean build artifacts
clean:
    swift package clean
    rm -rf build/

# Apply all patches under patches/ghostty/ to the vendored submodule.
# Idempotent: a no-op if the series is already applied. Errors (exit 1) on a
# patch that does not apply or on local edits beyond the series. Run after
# `git submodule update`; `build-libghostty` runs this first.
patch-ghostty:
    #!/usr/bin/env bash
    set -euo pipefail
    shopt -s nullglob
    patches=("$PWD"/patches/ghostty/*.patch)
    tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
    root=$PWD
    cd vendor/ghostty
    actual=$(export GIT_INDEX_FILE="$tmp/actual"; git read-tree HEAD; git add -u; git write-tree)
    # Validate the entire series in a scratch index and find the applied prefix.
    applied=$(export GIT_INDEX_FILE="$tmp/expected"; git read-tree HEAD
      matched=-1
      if [ "$actual" = "$(git rev-parse 'HEAD^{tree}')" ]; then matched=0; fi
      count=0
      for p in "${patches[@]}"; do
        git apply --cached "$p" || {
          echo "error: $(basename "$p") does not apply to vendor/ghostty@$(git rev-parse --short HEAD) — rebase it" >&2
          head=$(git rev-parse HEAD)
          pinned=$(git -C "$root" ls-tree HEAD vendor/ghostty | awk '{print $3}') || pinned=
          if [ -n "$pinned" ] && [ "$pinned" != "$head" ]; then
            echo "hint: vendor/ghostty is at $(git rev-parse --short "$head") but this checkout expects $(git rev-parse --short "$pinned"); run: git -C vendor/ghostty checkout -- . && git submodule update vendor/ghostty" >&2
          fi
          exit 1
        }
        count=$((count + 1))
        if [ "$actual" = "$(git write-tree)" ]; then matched=$count; fi
      done
      echo "$matched")
    if [ "$applied" -eq "${#patches[@]}" ]; then echo "ghostty patches already applied"; exit 0; fi
    if [ "$applied" -lt 0 ]; then
      echo "error: vendor/ghostty has local changes that aren't the patch series." >&2
      echo "Fold them into patches/ghostty/ or discard: git -C vendor/ghostty checkout -- ." >&2
      exit 1
    fi
    for p in "${patches[@]:$applied}"; do echo "Applying $(basename "$p")"; git apply "$p"; done

_private-ghostty-outputs:
    #!/usr/bin/env bash
    set -euo pipefail
    main=$(git worktree list --porcelain | sed -n '1s/^worktree //p')
    outputs=(vendor/ghostty/macos/GhosttyKit.xcframework vendor/ghostty/zig-out/share vendor/ghostty/zig-out/lib/ghostty-vt.xcframework)
    for dir in vendor vendor/ghostty vendor/ghostty/{macos,zig-out,zig-out/lib}; do
      if [[ -L "$dir" ]]; then
        echo "Refusing linked directory $dir" >&2
        exit 1
      fi
    done
    for output in "${outputs[@]}"; do
      if [[ -L "$output" && ( "$PWD" == "$main" || "$(readlink "$output")" != "$main/$output" ) ]]; then
        echo "Refusing unknown link $output" >&2
        exit 1
      fi
    done
    for output in "${outputs[@]}"; do
      if [[ -L "$output" ]]; then unlink "$output"; fi
    done

build-libghostty: build-daemon-libs

kit_options := "-Dapp-runtime=none -Doptimize=ReleaseFast -Dxcframework-target=native -Demit-macos-app=false"
vt_options := "-Demit-lib-vt=true -Demit-xcframework=true -Doptimize=ReleaseFast"
native_stamp := "vendor/ghostty/zig-out/.mistty-build"

_ghostty-build-inputs:
    #!/usr/bin/env bash
    set -euo pipefail
    export LC_ALL=C
    shopt -s nullglob
    git -C vendor/ghostty rev-parse HEAD
    for patch in patches/ghostty/*.patch; do shasum -a 256 "$patch"; done | shasum -a 256
    echo "{{kit_options}}"
    echo "{{vt_options}}"

build-daemon-libs: _private-ghostty-outputs patch-ghostty
    #!/usr/bin/env bash
    set -euo pipefail
    inputs=$(just _ghostty-build-inputs)
    rm -f "{{native_stamp}}"
    nix develop --command bash -ec 'cd vendor/ghostty && zig build {{kit_options}} && zig build {{vt_options}}'
    printf '%s\n' "$inputs" > "{{native_stamp}}"

# Enter the nix dev shell
dev:
    nix develop

# Initialize submodules (first-time setup)
setup:
    git submodule update --init --recursive
    @echo "Now run 'just build-libghostty' to build libghostty"

setup-worktree:
    #!/usr/bin/env bash
    set -euo pipefail
    main=$(git worktree list --porcelain | sed -n '1s/^worktree //p')
    if [[ "$PWD" == "$main" ]]; then
      echo "setup-worktree runs inside secondary worktrees only. Use 'just setup' in the main checkout."
      exit 1
    fi
    git submodule update --init vendor/ghostty
    just _private-ghostty-outputs
    inputs=$(just _ghostty-build-inputs)
    vt=vendor/ghostty/zig-out/lib/ghostty-vt.xcframework/macos-arm64_x86_64
    if [[ ! -f vendor/ghostty/macos/GhosttyKit.xcframework/Info.plist ||
          ! -d vendor/ghostty/zig-out/share/ghostty ||
          ! -d vendor/ghostty/zig-out/share/terminfo ||
          ! -f "$vt/Headers/module.modulemap" || ! -f "$vt/libghostty-vt.a" ||
          ! -f "{{native_stamp}}" || -L "{{native_stamp}}" ||
          "$(cat "{{native_stamp}}")" != "$inputs" ]]; then
      just build-daemon-libs
    fi

# Format Swift code (requires swift-format)
fmt:
    swift format --in-place --recursive Mistty/ MisttyTests/

# Check formatting without modifying
fmt-check:
    swift format --recursive Mistty/ MisttyTests/

# Show project info
info:
    @echo "Mistty — macOS terminal emulator"
    @echo ""
    @echo "Swift package:"
    @swift package describe 2>/dev/null | head -20
    @echo ""
    @echo "Ghostty submodule:"
    @git submodule status vendor/ghostty
