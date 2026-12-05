#!/usr/bin/env bash
set -euo pipefail

app="$1"
output="$2"
script_directory="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
signing_keychain=""
cleanup() {
    if [[ -n "$signing_keychain" ]]; then
        security delete-keychain "$signing_keychain" || true
    fi
    rm -rf "$work"
}
trap cleanup EXIT

resources="$app/Contents/Resources"
mkdir -p "$resources" "$output"
git archive HEAD audiobook_pipeline/pyproject.toml audiobook_pipeline/uv.lock audiobook_pipeline/src |
    tar -xf - -C "$resources"

zip="$output/YuTing-macOS.zip"
if [[ -n "${MACOS_CERTIFICATE_P12:-}${MACOS_CERTIFICATE_PASSWORD:-}" ]]; then
    : "${MACOS_CERTIFICATE_P12:?Missing Developer ID Application certificate}"
    : "${MACOS_CERTIFICATE_PASSWORD:?Missing Developer ID certificate password}"
    : "${ASC_KEY_ID:?Missing App Store Connect key ID for notarization}"
    : "${ASC_ISSUER_ID:?Missing App Store Connect issuer ID for notarization}"
    : "${ASC_PRIVATE_KEY:?Missing App Store Connect private key for notarization}"
    # shellcheck source=apple-signing.sh
    source "$script_directory/apple-signing.sh"
    import_certificate "$MACOS_CERTIFICATE_P12" "$MACOS_CERTIFICATE_PASSWORD" "$work"
    identity="$(security find-identity -v -p codesigning "$signing_keychain" |
        awk '/Developer ID Application:/ && !found { print $2; found=1 }')"
    [[ -n "$identity" ]] || { echo "No Developer ID Application identity found"; exit 1; }
    codesign --force --options runtime --timestamp --sign "$identity" --keychain "$signing_keychain" "$app"
    printf '%s\n' "$ASC_PRIVATE_KEY" > "$work/AuthKey.p8"
    ditto -c -k --sequesterRsrc --keepParent "$app" "$work/notarize.zip"
    xcrun notarytool submit "$work/notarize.zip" --wait --key "$work/AuthKey.p8" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID"
    xcrun stapler staple "$app"
    echo "Developer ID signed and notarized" > "$output/macos-signing.txt"
else
    codesign --force --sign - "$app"
    echo "Ad hoc signed, without Apple notarization" > "$output/macos-signing.txt"
fi

codesign --verify --deep --strict "$app"
rm -f "$zip"
ditto -c -k --sequesterRsrc --keepParent "$app" "$zip"
(cd "$output" && shasum -a 256 YuTing-macOS.zip > YuTing-macOS.zip.sha256)
