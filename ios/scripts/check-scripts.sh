#!/bin/bash
# Self-test of the release scripts: syntax, argument errors, and that each check fails on a tampered input.
# Builds and signs nothing; temporary copies only. With --app, also tampers copies of a built Release Reef.app.
set -euo pipefail

usage() {
    echo "usage: check-scripts.sh [--app PATH_TO_BUILT_RELEASE_REEF_APP]" >&2
    exit 2
}
app=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --app)
            [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || { echo "error: --app needs a value" >&2; usage; }
            app="$2"; shift 2 ;;
        -h|--help) usage ;;
        *) echo "error: unknown argument: $1" >&2; usage ;;
    esac
done

ios_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
scripts="$ios_dir/scripts"
checks="$scripts/release_checks.py"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/reef-check-scripts.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
failures=0
passed=0

# expect STATUS DESCRIPTION COMMAND...: the command must exit with STATUS.
expect() {
    local wanted="$1" what="$2"
    shift 2
    local status=0
    "$@" > "$scratch/out.txt" 2>&1 || status=$?
    if [[ $status -eq $wanted ]]; then
        passed=$((passed + 1))
        echo "ok   $what (exit $status)"
    else
        failures=$((failures + 1))
        echo "FAIL $what: exit $status, wanted $wanted" >&2
        sed 's/^/     /' "$scratch/out.txt" >&2
    fi
}

for script in "$scripts"/*.sh; do
    expect 0 "bash -n $(basename "$script")" bash -n "$script"
done
expect 0 "python syntax release_checks.py" python3 -I -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' "$checks"
expect 0 "workflow file exists" test -f "$(git -C "$ios_dir" rev-parse --show-toplevel)/.github/workflows/ios.yml"

# Argument errors exit 2 with usage.
expect 2 "validate: unknown flag" "$scripts/validate-release.sh" --bogus
expect 2 "validate: missing value" "$scripts/validate-release.sh" --app
expect 2 "validate: flag as value" "$scripts/validate-release.sh" --build-log --allow-dirty
expect 2 "validate: --require-unsigned without --app" "$scripts/validate-release.sh" --require-unsigned
expect 2 "archive: unknown flag" "$scripts/archive-unsigned.sh" --bogus
expect 2 "archive: bad runner" "$scripts/archive-unsigned.sh" --runner gradle --dry-run
expect 2 "archive: missing evidence" "$scripts/archive-unsigned.sh" --evidence "$scratch/missing.xcresult" --dry-run
expect 2 "simulator: no arguments" "$scripts/ci-simulator.sh"
expect 2 "simulator: missing value" "$scripts/ci-simulator.sh" --runtime
expect 2 "release_checks: no subcommand" python3 -I "$checks"
expect 2 "release_checks: short commit" python3 -I "$checks" manifest --out-dir "$scratch" --source-commit abc \
    --branch b --xcode x --sdk s --swift w --command c

# Wrong toolchain and missing simulator runtime fail visibly (exit 1).
expect 1 "validate: other Xcode refused" "$scripts/validate-release.sh" --allow-dirty --require-xcode 0.0
expect 1 "simulator: unknown runtime" "$scripts/ci-simulator.sh" --runtime "iOS 0.0" --device-type "iPhone 17e" --no-create

# Archive: a dry run plans without building; an existing output folder is refused.
expect 0 "archive: dry run" "$scripts/archive-unsigned.sh" --dry-run --releases-dir "$scratch/releases"
relative_plan() {
    mkdir -p "$scratch/cwd with space"
    (cd "$scratch/cwd with space" && "$scripts/archive-unsigned.sh" --dry-run --releases-dir "rel dir") \
        > "$scratch/plan.txt" 2>&1
    local wanted
    wanted="$(cd "$scratch/cwd with space" && pwd)/rel dir/$(git -C "$ios_dir" rev-parse HEAD)"
    grep -qF "would create $wanted" "$scratch/plan.txt" && grep -qF -- "-archivePath $(printf '%q' "$wanted/Reef.xcarchive")" "$scratch/plan.txt"
}
expect 0 "archive: relative releases dir with spaces becomes absolute" relative_plan
mkdir -p "$scratch/releases/$(git -C "$ios_dir" rev-parse HEAD)"
expect 1 "archive: existing folder refused" "$scripts/archive-unsigned.sh" --dry-run --releases-dir "$scratch/releases"
if [[ -n "$(git -C "$ios_dir" status --porcelain -- .)" ]]; then
    expect 1 "archive: uncommitted ios/ refused" "$scripts/archive-unsigned.sh" --releases-dir "$scratch/releases2"
    expect 1 "validate: uncommitted ios/ refused" "$scripts/validate-release.sh"
else
    echo "skip uncommitted-tree refusal (ios/ is clean)"
fi

# Project settings: the real ones pass, tampered ones fail.
(cd "$ios_dir" && xcodebuild -project Reef.xcodeproj -target Reef -configuration Release -sdk iphoneos \
    -showBuildSettings -json) > "$scratch/settings.json" 2> /dev/null
expect 0 "project: actual settings" python3 -I "$checks" project --settings-json "$scratch/settings.json" --ios-dir "$ios_dir"
tamper_settings() {
    python3 -I -c '
import json, sys
path, key, value = sys.argv[1:4]
data = json.load(open(path))
data[0]["buildSettings"][key] = value
json.dump(data, open(sys.argv[4], "w"))
' "$scratch/settings.json" "$1" "$2" "$scratch/tampered.json"
    python3 -I "$checks" project --settings-json "$scratch/tampered.json" --ios-dir "$ios_dir"
}
expect 1 "project: -Onone refused" tamper_settings SWIFT_OPTIMIZATION_LEVEL -Onone
expect 1 "project: DEBUG refused" tamper_settings SWIFT_ACTIVE_COMPILATION_CONDITIONS "DEBUG"
expect 1 "project: other bundle id refused" tamper_settings PRODUCT_BUNDLE_IDENTIFIER com.example.reef
expect 1 "project: old team JUGT636994 refused" tamper_settings DEVELOPMENT_TEAM JUGT636994
expect 1 "project: testability refused" tamper_settings ENABLE_TESTABILITY YES
expect 1 "project: Swift 5 refused" tamper_settings SWIFT_VERSION 5.0

# Source Info.plist policy: tampered copies of ios/ fail.
tamper_plist() {
    rm -rf "$scratch/ios"
    mkdir -p "$scratch/ios/Config" "$scratch/ios/Reef.xcodeproj"
    cp "$ios_dir/Config/Reef-Info.plist" "$scratch/ios/Config/"
    cp "$ios_dir/Reef.xcodeproj/project.pbxproj" "$scratch/ios/Reef.xcodeproj/"
    "$@"
    python3 -I "$checks" project --settings-json "$scratch/settings.json" --ios-dir "$scratch/ios"
}
expect 0 "plist: copy passes" tamper_plist true
expect 1 "plist: arbitrary loads refused" tamper_plist \
    plutil -insert NSAppTransportSecurity.NSAllowsArbitraryLoads -bool YES "$scratch/ios/Config/Reef-Info.plist"
expect 1 "plist: other ATS host refused" tamper_plist \
    plutil -insert "NSAppTransportSecurity.NSExceptionDomains.example\.com" -dictionary "$scratch/ios/Config/Reef-Info.plist"
expect 1 "plist: extra background mode refused" tamper_plist \
    plutil -insert UIBackgroundModes -string fetch -append "$scratch/ios/Config/Reef-Info.plist"
expect 1 "plist: package manifest refused" tamper_plist touch "$scratch/ios/Package.swift"

# Build logs.
good='/x/swiftc -module-name Reef -O -swift-version 6 -warnings-as-errors -c'
printf '%s\n** BUILD SUCCEEDED **\n' "$good" > "$scratch/good.log"
printf '%s\n** BUILD SUCCEEDED **\n' "${good/-O /-Onone }" > "$scratch/onone.log"
printf '%s -DDEBUG\n** BUILD SUCCEEDED **\n' "$good" > "$scratch/debug.log"
printf '%s -D DEBUG\n** BUILD SUCCEEDED **\n' "$good" > "$scratch/debug2.log"
printf '** BUILD SUCCEEDED **\n' > "$scratch/empty.log"
printf '%s\n** ARCHIVE FAILED **\n' "$good" > "$scratch/failed.log"
expect 0 "build-log: optimized passes" python3 -I "$checks" build-log --log "$scratch/good.log"
expect 1 "build-log: -Onone refused" python3 -I "$checks" build-log --log "$scratch/onone.log"
expect 1 "build-log: -DDEBUG refused" python3 -I "$checks" build-log --log "$scratch/debug.log"
expect 1 "build-log: -D DEBUG refused" python3 -I "$checks" build-log --log "$scratch/debug2.log"
expect 1 "build-log: no compile refused" python3 -I "$checks" build-log --log "$scratch/empty.log"
expect 1 "build-log: failure refused" python3 -I "$checks" build-log --log "$scratch/failed.log"

# Signing inspection: argument errors, and synthetic decoded profiles (actual dates come only from a real one).
expect 2 "inspect: no input" "$scripts/inspect-signing.sh"
expect 2 "inspect: two inputs" "$scripts/inspect-signing.sh" --app a --profile b
expect 1 "inspect: missing IPA" "$scripts/inspect-signing.sh" --ipa "$scratch/missing.ipa"
profile_case() {
    python3 -I -c '
import datetime, plistlib, sys
team, app_id, days, task_allow, device = sys.argv[2:7]
now = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
plistlib.dump({"Name": "synthetic", "UUID": "0", "TeamIdentifier": [team],
               "CreationDate": now - datetime.timedelta(days=1),
               "ExpirationDate": now + datetime.timedelta(days=float(days)),
               "Entitlements": {"application-identifier": app_id, "get-task-allow": task_allow == "yes"},
               "ProvisionedDevices": [device],
               "DeveloperCertificates": [b"other-certificate" if team == "wrongcert" else b"fake-certificate"]},
              open(sys.argv[1], "wb"))
' "$scratch/profile.plist" "$@"
    python3 -I "$checks" profile --decoded "$scratch/profile.plist" --expect-device 00008030-TEST \
        --expect-certificate "$(printf 'fake-certificate' | shasum -a 1 | awk '{ print toupper($1) }')"
}
expect 0 "profile: development profile passes" profile_case 73ZXCGB2HV 73ZXCGB2HV.com.dreamingofu.reef 30 yes 00008030-TEST
expect 1 "profile: expired refused" profile_case 73ZXCGB2HV 73ZXCGB2HV.com.dreamingofu.reef -1 yes 00008030-TEST
expect 1 "profile: old team JUGT636994 refused" profile_case JUGT636994 JUGT636994.com.dreamingofu.reef 30 yes 00008030-TEST
expect 1 "profile: other app refused" profile_case 73ZXCGB2HV 73ZXCGB2HV.com.example.other 30 yes 00008030-TEST
expect 1 "profile: distribution refused" profile_case 73ZXCGB2HV 73ZXCGB2HV.com.dreamingofu.reef 30 no 00008030-TEST
expect 1 "profile: device missing refused" profile_case 73ZXCGB2HV 73ZXCGB2HV.com.dreamingofu.reef 30 yes 00008030-OTHER
expect 1 "profile: other certificate refused" profile_case wrongcert 73ZXCGB2HV.com.dreamingofu.reef 30 yes 00008030-TEST

# Signed export: argument errors, a missing or wrong profile is refused before anything builds, and the
# template only accepts a real UUID.
expect 2 "export: no profile" "$scripts/export-development.sh"
expect 2 "export: bad runner" "$scripts/export-development.sh" --profile x --runner gradle
expect 1 "export: missing profile refused" "$scripts/export-development.sh" --profile "$scratch/missing.mobileprovision" --dry-run
template="$ios_dir/Config/ExportOptions-Debugging.plist"
expect 0 "export options: UUID filled in" python3 -I "$checks" export-options --template "$template" \
    --profile-uuid 01234567-89AB-CDEF-0123-456789ABCDEF --out "$scratch/ExportOptions.plist"
expect 0 "export options: pinned manual identity and profile" python3 -I -c '
import plistlib, sys
o = plistlib.load(open(sys.argv[1], "rb"))
assert o["signingStyle"] == "manual" and o["teamID"] == "73ZXCGB2HV" and o["method"] == "debugging", o
assert o["signingCertificate"] == "4D2B26B4F98FB2A974080181572E3199DD595587", o
assert o["provisioningProfiles"] == {"com.dreamingofu.reef": "01234567-89AB-CDEF-0123-456789ABCDEF"}, o
' "$scratch/ExportOptions.plist"
expect 1 "export options: placeholder kept refused" python3 -I "$checks" export-options --template "$template" \
    --profile-uuid EXISTING_REEF_DEVELOPMENT_PROFILE_UUID --out "$scratch/ExportOptions2.plist"
old_team_template() {
    cp "$template" "$scratch/OldTeam.plist" && plutil -replace teamID -string JUGT636994 "$scratch/OldTeam.plist" \
        || return 2
    python3 -I "$checks" export-options --template "$scratch/OldTeam.plist" \
        --profile-uuid 01234567-89AB-CDEF-0123-456789ABCDEF --out "$scratch/ExportOptions3.plist"
}
expect 1 "export options: old team JUGT636994 template refused" old_team_template
scripts_pin_team() {
    grep -qx 'team="73ZXCGB2HV"' "$scripts/inspect-signing.sh" \
        && grep -qx 'team="73ZXCGB2HV"' "$scripts/export-development.sh" \
        && grep -qx 'identity_sha1="4D2B26B4F98FB2A974080181572E3199DD595587"' "$scripts/inspect-signing.sh" \
        && grep -qx 'identity_sha1="4D2B26B4F98FB2A974080181572E3199DD595587"' "$scripts/export-development.sh"
}
expect 0 "inspect/export: pinned to team 73ZXCGB2HV and the existing identity" scripts_pin_team
uses_provisioning_updates() { grep -v '^ *#' "$scripts/export-development.sh" | grep -q -- -allowProvisioningUpdates; }
expect 1 "export: never passes -allowProvisioningUpdates" uses_provisioning_updates

# A built app, tampered copies.
if [[ -n "$app" ]]; then
    tamper_app() {
        rm -rf "$scratch/Reef.app"
        ditto "$app" "$scratch/Reef.app"
        "$@"
        python3 -I "$checks" app --app "$scratch/Reef.app" --require-unsigned
    }
    expect 0 "app: copy passes" tamper_app true
    expect 1 "inspect: unsigned app is not installable" "$scripts/inspect-signing.sh" --app "$app"
    expect 1 "app: other bundle id refused" tamper_app plutil -replace CFBundleIdentifier -string com.example.reef "$scratch/Reef.app/Info.plist"
    expect 1 "app: arbitrary loads refused" tamper_app \
        plutil -insert NSAppTransportSecurity.NSAllowsArbitraryLoads -bool YES "$scratch/Reef.app/Info.plist"
    expect 1 "app: test bundle refused" tamper_app mkdir -p "$scratch/Reef.app/PlugIns/ReefTests.xctest"
    expect 1 "app: signature refused" tamper_app mkdir -p "$scratch/Reef.app/_CodeSignature"
    append_marker() { printf 'FixtureServer' >> "$scratch/Reef.app/Reef"; }
    expect 1 "app: fixture code refused" tamper_app append_marker
    expect 1 "app: debug dylib refused" tamper_app touch "$scratch/Reef.app/Reef.debug.dylib"

    # The manifest and checksums over an archive-shaped folder holding a copy of the app.
    fake_archive() {
        local out="$scratch/release"
        rm -rf "$out"
        mkdir -p "$out/Reef.xcarchive/Products/Applications"
        ditto "$app" "$out/Reef.xcarchive/Products/Applications/Reef.app"
        plutil -create xml1 "$out/Reef.xcarchive/Info.plist"
        plutil -insert SchemeName -string Reef "$out/Reef.xcarchive/Info.plist"
        plutil -insert CreationDate -date 2026-10-22T20:00:00Z "$out/Reef.xcarchive/Info.plist"
        printf '** ARCHIVE SUCCEEDED **\n' > "$out/archive.log"
        ditto -c -k --keepParent "$out/Reef.xcarchive" "$out/Reef-test.xcarchive.zip"
        python3 -I "$checks" manifest --out-dir "$out" --source-commit "$(git -C "$ios_dir" rev-parse HEAD)" \
            --branch test --xcode "$(xcodebuild -version | head -n 1)" --sdk test --swift test --command "test" \
            --evidence "$checks"
        python3 -I -c '
import json, sys
m = json.load(open(sys.argv[1]))
assert m["bundle_id"] == "com.dreamingofu.reef" and m["version"] == "1.0.0" and m["ready"] is False, m
assert m["signing"].startswith("UNSIGNED"), m["signing"]
assert m["toolchain"]["archive_info"]["CreationDate"] == "2026-10-22T20:00:00Z", m["toolchain"]
assert sorted(a["file"] for a in m["artifacts"]) == ["Reef-test.xcarchive.zip", "archive.log"], m["artifacts"]
' "$out/manifest.json"
        (cd "$out" && shasum -a 256 Reef-test.xcarchive.zip archive.log manifest.json > SHA256SUMS \
            && shasum -a 256 -c SHA256SUMS)
    }
    expect 0 "manifest: archive-shaped folder" fake_archive
else
    echo "skip built-app tampering (no --app)"
fi

echo "check-scripts: $passed passed, $failures failed"
[[ $failures -eq 0 ]]
