#!/usr/bin/env bash
set -euo pipefail

: "${IOS_CERTIFICATE_P12:?Missing Apple Distribution certificate}"
: "${IOS_CERTIFICATE_PASSWORD:?Missing Apple Distribution certificate password}"
: "${IOS_PROVISIONING_PROFILE:?Missing App Store provisioning profile}"
: "${ASC_KEY_ID:?Missing App Store Connect key ID}"
: "${ASC_ISSUER_ID:?Missing App Store Connect issuer ID}"
: "${ASC_PRIVATE_KEY:?Missing App Store Connect private key}"

version="$1"
build_number="$2"
work="$(mktemp -d)"
signing_keychain=""
installed_profile=""
cleanup() {
    if [[ -n "$installed_profile" ]]; then
        rm -f "$installed_profile"
    fi
    if [[ -n "$signing_keychain" ]]; then
        security delete-keychain "$signing_keychain" || true
    fi
    rm -rf "$work"
}
trap cleanup EXIT

script_directory="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=apple-signing.sh
source "$script_directory/apple-signing.sh"
import_certificate "$IOS_CERTIFICATE_P12" "$IOS_CERTIFICATE_PASSWORD" "$work"

printf '%s' "$IOS_PROVISIONING_PROFILE" | base64 -D > "$work/profile.mobileprovision"
security cms -D -i "$work/profile.mobileprovision" > "$work/profile.plist"
team="$(/usr/libexec/PlistBuddy -c 'Print :TeamIdentifier:0' "$work/profile.plist")"
profile_name="$(/usr/libexec/PlistBuddy -c 'Print :Name' "$work/profile.plist")"
profile_uuid="$(/usr/libexec/PlistBuddy -c 'Print :UUID' "$work/profile.plist")"
app_identifier="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:application-identifier' "$work/profile.plist")"
[[ "$app_identifier" == "$team.com.gdy.yuting" ]] || { echo "Provisioning profile must match com.gdy.yuting"; exit 1; }

profiles="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
mkdir -p "$profiles"
installed_profile="$profiles/$profile_uuid.mobileprovision"
cp "$work/profile.mobileprovision" "$installed_profile"

xcodebuild archive -project ios_app/YuTing.xcodeproj -scheme YuTing -configuration Release \
    -destination 'generic/platform=iOS' -archivePath "$work/YuTing.xcarchive" \
    MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="$build_number" \
    DEVELOPMENT_TEAM="$team" CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY='Apple Distribution' \
    PROVISIONING_PROFILE_SPECIFIER="$profile_name"

python3 - "$work/ExportOptions.plist" "$team" "$profile_name" <<'PY'
import plistlib
import sys

with open(sys.argv[1], "wb") as output:
    plistlib.dump({
        "method": "app-store-connect",
        "destination": "export",
        "signingStyle": "manual",
        "teamID": sys.argv[2],
        "signingCertificate": "Apple Distribution",
        "provisioningProfiles": {"com.gdy.yuting": sys.argv[3]},
        "manageAppVersionAndBuildNumber": False,
    }, output)
PY

xcodebuild -exportArchive -archivePath "$work/YuTing.xcarchive" \
    -exportPath "$work/export" -exportOptionsPlist "$work/ExportOptions.plist"

packages=("$work/export/"*.ipa)
[[ "${#packages[@]}" -eq 1 && -f "${packages[0]}" ]] || { echo "Expected one exported iOS package"; exit 1; }
key_path="$work/AuthKey_$ASC_KEY_ID.p8"
printf '%s\n' "$ASC_PRIVATE_KEY" > "$key_path"
xcrun altool --upload-app -t ios -f "${packages[0]}" \
    --api-key "$ASC_KEY_ID" --api-issuer "$ASC_ISSUER_ID" --p8-file-path "$key_path"
