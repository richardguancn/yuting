#!/usr/bin/env bash

# Called from a GitHub-hosted runner. The caller owns the temporary directory.
import_certificate() {
    local encoded_certificate="$1"
    local certificate_password="$2"
    local work="$3"
    local keychain_password
    keychain_password="$(openssl rand -hex 24)"
    signing_keychain="$work/signing.keychain-db"

    printf '%s' "$encoded_certificate" | base64 -D > "$work/certificate.p12"
    security create-keychain -p "$keychain_password" "$signing_keychain"
    security set-keychain-settings -lut 7200 "$signing_keychain"
    security unlock-keychain -p "$keychain_password" "$signing_keychain"
    security import "$work/certificate.p12" -P "$certificate_password" -k "$signing_keychain" -T /usr/bin/codesign
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$keychain_password" "$signing_keychain" >/dev/null
    security list-keychains -d user -s "$signing_keychain"
}
