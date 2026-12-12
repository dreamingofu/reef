#!/bin/bash
# For use once a Reef development profile is installed. Builds the development-signed Release archive and IPA of
# a clean commit with MANUAL signing pinned to team 73ZXCGB2HV (the owner's), the existing identity (certificate
# SHA-1 4D2B26B4F98FB2A974080181572E3199DD595587, subject OU=73ZXCGB2HV; the JUGT636994 suffix in its common name is
# not a team ID) and that already installed Reef development profile. Never passes -allowProvisioningUpdates, so
# Xcode creates no profile, certificate, device or app id. The profile is checked before anything is built and the
# IPA after; uploads and publishes nothing.
set -euo pipefail

usage() {
    cat >&2 <<'EOF'
usage: export-development.sh --profile PATH [--expect-device HARDWARE_UDID] [--runner wrapper|raw]
                             [--releases-dir DIR] [--dry-run]
  --profile        the existing Reef development .mobileprovision, already installed for Xcode
  --expect-device  the iPhone's hardware UDID that the profile must include
  --runner         wrapper: `agent-workflow xcode` (local default); raw: plain xcodebuild
  --releases-dir   default ~/.local/share/reef-native-ios/releases (output: <commit>-signed/)
  --dry-run        run every check and print the plan; builds and signs nothing
EOF
    exit 2
}

profile=""
expect_device=""
runner="wrapper"
releases_dir="$HOME/.local/share/reef-native-ios/releases"
dry_run=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) dry_run=1; shift ;;
        --profile|--expect-device|--runner|--releases-dir)
            [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || { echo "error: $1 needs a value" >&2; usage; }
            case "$1" in
                --profile) profile="$2" ;;
                --expect-device) expect_device="$2" ;;
                --runner) runner="$2" ;;
                --releases-dir) releases_dir="$2" ;;
            esac
            shift 2 ;;
        -h|--help) usage ;;
        *) echo "error: unknown argument: $1" >&2; usage ;;
    esac
done
[[ -n "$profile" ]] || { echo "error: --profile is required" >&2; usage; }
# Absolute, so the archive path means the same after `cd ios`.
case "$releases_dir" in
    /*) ;;
    *) releases_dir="$PWD/$releases_dir" ;;
esac
case "$runner" in
    wrapper) xcodebuild_cmd=(agent-workflow xcode) ;;
    raw) xcodebuild_cmd=(xcodebuild) ;;
    *) echo "error: --runner must be wrapper or raw" >&2; usage ;;
esac

ios_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
scripts="$ios_dir/scripts"
repo="$(git -C "$ios_dir" rev-parse --show-toplevel)"
team="73ZXCGB2HV"
identity_sha1="4D2B26B4F98FB2A974080181572E3199DD595587"

# The profile: team 73ZXCGB2HV, Reef's app id, development, not expired, the existing identity's certificate.
device_args=()
[[ -n "$expect_device" ]] && device_args=(--expect-device "$expect_device")
inspection="$("$scripts/inspect-signing.sh" --profile "$profile" "${device_args[@]+"${device_args[@]}"}")" || {
    printf '%s\n' "$inspection"
    echo "FAIL export: the profile is not the existing, valid Reef development profile" >&2
    exit 1
}
printf '%s\n' "$inspection" | grep -v '^UUID='
uuid="$(printf '%s\n' "$inspection" | sed -n 's/^UUID=//p')"
installed=0
for folder in "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles" "$HOME/Library/MobileDevice/Provisioning Profiles"; do
    [[ -f "$folder/$uuid.mobileprovision" ]] && installed=1
done
[[ $installed -eq 1 ]] || {
    echo "FAIL export: profile $uuid is not installed for Xcode (Provisioning Profiles folder); the owner installs it" >&2
    exit 1
}
security find-identity -v -p codesigning | grep -q "$identity_sha1" || {
    echo "FAIL export: the existing identity $identity_sha1 is not in the keychain" >&2
    exit 1
}

if [[ $dry_run -eq 1 ]]; then
    "$scripts/validate-release.sh" --allow-dirty
else
    "$scripts/validate-release.sh"
fi
commit="$(git -C "$repo" rev-parse HEAD)"
out="$releases_dir/$commit-signed"
[[ ! -e "$out" ]] || { echo "FAIL export: $out already exists" >&2; exit 1; }
archive_args=(clean archive -project Reef.xcodeproj -scheme Reef -configuration Release
              -destination "generic/platform=iOS" -archivePath "$out/Reef.xcarchive"
              CODE_SIGN_STYLE=Manual "DEVELOPMENT_TEAM=$team" "CODE_SIGN_IDENTITY=$identity_sha1"
              "PROVISIONING_PROFILE_SPECIFIER=$uuid")
export_args=(-exportArchive -archivePath "$out/Reef.xcarchive" -exportPath "$out/export"
             -exportOptionsPlist "$out/ExportOptions.plist")
if [[ $dry_run -eq 1 ]]; then
    echo "DRY RUN: would create $out and run:"
    echo "  cd $(printf '%q' "$ios_dir") && ${xcodebuild_cmd[*]} $(printf '%q ' "${archive_args[@]}")"
    echo "  xcodebuild $(printf '%q ' "${export_args[@]}")"
    echo "  then inspect-signing.sh --ipa, SHA256SUMS"
    exit 0
fi

mkdir -p "$out"
python3 -I "$scripts/release_checks.py" export-options --template "$ios_dir/Config/ExportOptions-Debugging.plist" \
    --profile-uuid "$uuid" --out "$out/ExportOptions.plist"
(cd "$ios_dir" && "${xcodebuild_cmd[@]}" "${archive_args[@]}") > "$out/archive.log" 2>&1 || {
    tail -n 40 "$out/archive.log" >&2
    echo "FAIL export: signed archive failed (log $out/archive.log)" >&2
    exit 1
}
xcodebuild "${export_args[@]}" > "$out/export.log" 2>&1 || {
    tail -n 40 "$out/export.log" >&2
    echo "FAIL export: export failed (log $out/export.log)" >&2
    exit 1
}
"$scripts/inspect-signing.sh" --ipa "$out/export/Reef.ipa" "${device_args[@]+"${device_args[@]}"}" \
    | tee "$out/signing.txt"
(cd "$out" && shasum -a 256 export/Reef.ipa archive.log export.log signing.txt > SHA256SUMS \
    && shasum -a 256 -c SHA256SUMS)
echo "development IPA: $out/export/Reef.ipa (expiration: see EXPIRES in $out/signing.txt)"
