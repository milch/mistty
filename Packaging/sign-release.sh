#!/bin/bash
set -euo pipefail
umask 077

: "${APPLE_TEAM_ID:?Missing expected Apple Developer team ID}"
: "${DEVELOPER_ID_P12_BASE64:?Missing Developer ID Application certificate}"
: "${DEVELOPER_ID_P12_PASSWORD:?Missing certificate password}"
: "${ASC_KEY_P8_BASE64:?Missing App Store Connect team key}"
: "${ASC_KEY_ID:?Missing App Store Connect key ID}"
: "${ASC_ISSUER_ID:?Missing App Store Connect issuer ID}"

app=build/Mistty.app
work=$(mktemp -d "${RUNNER_TEMP:?}/mistty-sign.XXXXXXXX")
keychain="$work/signing.keychain-db"
cleanup() {
    if [[ -f "$keychain" ]]; then
        security delete-keychain "$keychain" || true
    fi
    rm -rf "$work"
}
trap cleanup EXIT

printf '%s' "$DEVELOPER_ID_P12_BASE64" | base64 -D > "$work/signing.p12"
printf '%s' "$ASC_KEY_P8_BASE64" | base64 -D > "$work/key.p8"
unset DEVELOPER_ID_P12_BASE64 ASC_KEY_P8_BASE64
password=$(openssl rand -hex 32)
security create-keychain -p "$password" "$keychain"
security unlock-keychain -p "$password" "$keychain"
security import "$work/signing.p12" -k "$keychain" -P "$DEVELOPER_ID_P12_PASSWORD" -T /usr/bin/codesign
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain" >/dev/null
unset password DEVELOPER_ID_P12_PASSWORD
rm "$work/signing.p12"

identity=$(security find-identity -v -p codesigning "$keychain" |
    awk -v team="$APPLE_TEAM_ID" '/"Developer ID Application: / && index($0, "(" team ")\"") {print $2}')
if [[ ! "$identity" =~ ^[A-Fa-f0-9]{40}$ ]]; then
    echo "::error::Expected exactly one valid Developer ID Application identity for the configured Apple team"
    exit 1
fi

sign() {
    codesign --force --timestamp --options runtime --keychain "$keychain" \
        --sign "$identity" --identifier "$1" "$2"
}

sign com.mistty.app.cli "$app/Contents/MacOS/mistty-cli"
sign com.mistty.app.misttyd "$app/Contents/MacOS/misttyd"
if [[ -d "$app/Contents/Library/LaunchAgents" || -f "$app/Contents/MacOS/mistty-agent" ]]; then
    sign com.mistty.app.misttyd.agent "$app/Contents/MacOS/mistty-agent"
fi
sign com.mistty.app "$app"
codesign --verify --strict --deep --verbose=2 "$app"
security delete-keychain "$keychain"

ditto -c -k --sequesterRsrc --keepParent "$app" "$work/Mistty.zip"
auth=(--key "$work/key.p8" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID")
result="$work/submission.json"
if ! xcrun notarytool submit "$work/Mistty.zip" "${auth[@]}" --wait --timeout 40m --output-format json > "$result" ||
   [[ $(plutil -extract status raw "$result") != Accepted ]]; then
    cat "$result"
    if id=$(plutil -extract id raw "$result" 2>/dev/null); then
        xcrun notarytool log "$id" "${auth[@]}" || true
    fi
    exit 1
fi
cat "$result"
xcrun stapler staple "$app"
xcrun stapler validate "$app"
spctl --assess --type execute --verbose=4 "$app"
