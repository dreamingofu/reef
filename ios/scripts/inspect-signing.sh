#!/bin/bash
# Inspects a development-signed Reef build: the code signature, its team and signing certificate (the existing
# identity only), and the embedded provisioning profile's ACTUAL creation and expiration dates, devices and
# certificate end dates. Read-only: signs, installs and changes nothing. Fails for an unsigned app, a missing
# profile, another team, app or certificate, or an expired profile.
set -euo pipefail

usage() {
    cat >&2 <<'EOF'
usage: inspect-signing.sh (--app PATH | --ipa PATH | --profile PATH) [--expect-device HARDWARE_UDID]
  --app            a signed Reef.app (from an exported IPA's Payload or a signed archive)
  --ipa            an exported Reef .ipa (unzipped to a temporary folder)
  --profile        a .mobileprovision file alone
  --expect-device  the iPhone's hardware UDID (not the CoreDevice identifier) that must be provisioned
EOF
    exit 2
}

app=""
ipa=""
profile=""
expect_device=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --app|--ipa|--profile|--expect-device)
            [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || { echo "error: $1 needs a value" >&2; usage; }
            case "$1" in
                --app) app="$2" ;;
                --ipa) ipa="$2" ;;
                --profile) profile="$2" ;;
                --expect-device) expect_device="$2" ;;
            esac
            shift 2 ;;
        -h|--help) usage ;;
        *) echo "error: unknown argument: $1" >&2; usage ;;
    esac
done
given=0
for value in "$app" "$ipa" "$profile"; do
    [[ -n "$value" ]] && given=$((given + 1))
done
[[ $given -eq 1 ]] || { echo "error: give exactly one of --app, --ipa, --profile" >&2; usage; }

checks="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/release_checks.py"
team="73ZXCGB2HV"
identity_sha1="4D2B26B4F98FB2A974080181572E3199DD595587"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/reef-inspect-signing.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT

if [[ -n "$ipa" ]]; then
    [[ -f "$ipa" ]] || { echo "FAIL signing: no such IPA: $ipa" >&2; exit 1; }
    ditto -x -k "$ipa" "$scratch/ipa"
    apps=("$scratch"/ipa/Payload/*.app)
    [[ ${#apps[@]} -eq 1 && -d "${apps[0]}" ]] || { echo "FAIL signing: expected one app in Payload/" >&2; exit 1; }
    app="${apps[0]}"
fi

if [[ -n "$app" ]]; then
    [[ -d "$app" ]] || { echo "FAIL signing: no such app: $app" >&2; exit 1; }
    if ! codesign --verify --deep --strict --verbose=2 "$app" > "$scratch/verify.txt" 2>&1; then
        sed 's/^/  /' "$scratch/verify.txt" >&2
        echo "FAIL signing: the code signature does not verify (an unsigned build cannot be installed)" >&2
        exit 1
    fi
    echo "OK signature verifies"
    codesign --display --verbose=2 "$app" > "$scratch/display.txt" 2>&1
    grep -E '^(Identifier|Authority|TeamIdentifier|Timestamp|Signed Time)=' "$scratch/display.txt" | sed 's/^/INFO /'
    signed_team="$(sed -n 's/^TeamIdentifier=//p' "$scratch/display.txt")"
    [[ "$signed_team" == "$team" ]] || { echo "FAIL signing: signed by team '$signed_team', need $team" >&2; exit 1; }
    codesign --display --extract-certificates="$scratch/leaf" "$app" > /dev/null 2>&1
    leaf_sha1="$(shasum -a 1 "$scratch/leaf0" | awk '{ print toupper($1) }')"
    echo "INFO signing certificate SHA-1 $leaf_sha1"
    [[ "$leaf_sha1" == "$identity_sha1" ]] || {
        echo "FAIL signing: signed with certificate $leaf_sha1, not the existing identity $identity_sha1" >&2
        exit 1
    }
    bundle="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")"
    [[ "$bundle" == "com.dreamingofu.reef" ]] || { echo "FAIL signing: bundle id '$bundle'" >&2; exit 1; }
    profile="$app/embedded.mobileprovision"
    [[ -f "$profile" ]] || { echo "FAIL signing: no embedded.mobileprovision (not a development-signed build)" >&2; exit 1; }
fi

[[ -f "$profile" ]] || { echo "FAIL signing: no such profile: $profile" >&2; exit 1; }
security cms -D -i "$profile" > "$scratch/profile.plist" 2> "$scratch/cms.err" || {
    cat "$scratch/cms.err" >&2
    echo "FAIL signing: could not decode the profile" >&2
    exit 1
}
mkdir "$scratch/certs"
device_args=()
[[ -n "$expect_device" ]] && device_args=(--expect-device "$expect_device")
status=0
python3 -I "$checks" profile --decoded "$scratch/profile.plist" --expect-team "$team" --cert-dir "$scratch/certs" \
    --expect-certificate "$identity_sha1" \
    "${device_args[@]+"${device_args[@]}"}" || status=$?
for certificate in "$scratch"/certs/*.der; do
    [[ -f "$certificate" ]] || continue
    echo "INFO certificate: $(openssl x509 -inform DER -in "$certificate" -noout -subject -enddate | tr '\n' ' ')"
done
exit $status
