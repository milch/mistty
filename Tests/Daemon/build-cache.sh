#!/bin/bash
set -euo pipefail

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp justfile "$tmp"
cd "$tmp"
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_AUTHOR_NAME=Fixture GIT_AUTHOR_EMAIL=fixture@example.invalid
export GIT_COMMITTER_NAME=$GIT_AUTHOR_NAME GIT_COMMITTER_EMAIL=$GIT_AUTHOR_EMAIL
git init -q
git commit --allow-empty -qm fixture
git worktree add -q --detach secondary
cp justfile secondary/
cd secondary
mkdir -p bin patches/ghostty vendor/ghostty
export PATH="$PWD/bin:$PATH"
cat > bin/nix <<'NIX'
#!/bin/bash
echo build >> builds
exit "${BUILD_STATUS:-0}"
NIX
chmod +x bin/nix
(
    cd vendor/ghostty
    git init -q
    echo original > source
    git add source
    git commit -qm original
    echo patched > source
    git diff > ../../patches/ghostty/fixture.patch
    git restore source
    vt=zig-out/lib/ghostty-vt.xcframework/macos-arm64_x86_64
    mkdir -p macos/GhosttyKit.xcframework zig-out/share/{ghostty,terminfo} "$vt/Headers"
    touch macos/GhosttyKit.xcframework/Info.plist "$vt/Headers/module.modulemap" "$vt/libghostty-vt.a"
)

git -c protocol.file.allow=always submodule add -q ./ghostty vendor/ghostty

expectBuilds() {
    just setup-worktree
    test "$(grep -c build builds)" = "$1"
}

expectBuilds 1
expectBuilds 1
echo >> patches/ghostty/fixture.patch
expectBuilds 2
git -C vendor/ghostty commit --allow-empty -qm revision
git add vendor/ghostty
expectBuilds 3
sed -i '' 's/ReleaseFast/ReleaseSafe/g' justfile
expectBuilds 4
expectBuilds 4
if BUILD_STATUS=1 just build-daemon-libs > failure.log 2>&1; then exit 1; fi
expectBuilds 6
echo 'PASS native build cache'
