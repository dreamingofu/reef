#!/bin/bash
# Builds the optimized, UNSIGNED Release archive of Reef from a clean, committed ios/ tree, verifies it, and writes
# a manifest and SHA-256 checksums to RELEASES_DIR/<source commit>/. Refuses a dirty tree, an existing output
# folder (no second archive of the same commit) and any other Xcode. Signs, uploads and publishes nothing; the
# result is not an installable IPA.
set -euo pipefail

usage() {
    cat >&2 <<'EOF'
usage: archive-unsigned.sh [--runner wrapper|raw] [--releases-dir DIR] [--evidence PATH]... [--dry-run]
  --runner        wrapper: `agent-workflow xcode` (isolated DerivedData, local default); raw: plain xcodebuild (CI)
  --releases-dir  default ~/.local/share/reef-native-ios/releases
  --evidence      test evidence to name in the manifest (xcresult, reports); must exist; repeatable
  --dry-run       validate (uncommitted changes reported, not refused) and print the plan; builds nothing
EOF
    exit 2
}

runner="wrapper"
releases_dir="$HOME/.local/share/reef-native-ios/releases"
dry_run=0
evidence=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) dry_run=1; shift ;;
        --runner|--releases-dir|--evidence)
            [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || { echo "error: $1 needs a value" >&2; usage; }
            case "$1" in
                --runner) runner="$2" ;;
                --releases-dir) releases_dir="$2" ;;
                --evidence) evidence+=("$2") ;;
            esac
            shift 2 ;;
        -h|--help) usage ;;
        *) echo "error: unknown argument: $1" >&2; usage ;;
    esac
done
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
for path in "${evidence[@]+"${evidence[@]}"}"; do
    [[ -e "$path" ]] || { echo "error: evidence not found: $path" >&2; exit 2; }
done

ios_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
scripts="$ios_dir/scripts"
repo="$(git -C "$ios_dir" rev-parse --show-toplevel)"

if [[ $dry_run -eq 1 ]]; then
    "$scripts/validate-release.sh" --allow-dirty
else
    "$scripts/validate-release.sh"
fi
commit="$(git -C "$repo" rev-parse HEAD)"
branch="$(git -C "$repo" rev-parse --abbrev-ref HEAD)"
out="$releases_dir/$commit"
archive_args=(clean archive -project Reef.xcodeproj -scheme Reef -configuration Release
              -destination "generic/platform=iOS" -archivePath "$out/Reef.xcarchive" CODE_SIGNING_ALLOWED=NO)
command_text="cd $(printf '%q' "$ios_dir") && ${xcodebuild_cmd[*]} $(printf '%q ' "${archive_args[@]}")"

if [[ -e "$out" ]]; then
    echo "FAIL archive: $out already exists; this commit was archived (remove it deliberately to rebuild)" >&2
    exit 1
fi
if [[ $dry_run -eq 1 ]]; then
    echo "DRY RUN: would create $out and run:"
    echo "  $command_text"
    echo "  then: validate-release.sh --app <archive app> --require-unsigned --build-log $out/archive.log,"
    echo "  ditto zip, manifest.json, SHA256SUMS (shasum -a 256 -c)"
    exit 0
fi
command -v "${xcodebuild_cmd[0]}" >/dev/null || { echo "FAIL archive: ${xcodebuild_cmd[0]} not found" >&2; exit 1; }

mkdir -p "$out"
echo "archiving $commit into $out"
set +e
(cd "$ios_dir" && "${xcodebuild_cmd[@]}" "${archive_args[@]}") > "$out/archive.log" 2>&1
status=$?
set -e
if [[ $status -ne 0 ]]; then
    tail -n 40 "$out/archive.log" >&2
    echo "FAIL archive: xcodebuild exited $status (log $out/archive.log)" >&2
    exit 1
fi

app="$out/Reef.xcarchive/Products/Applications/Reef.app"
"$scripts/validate-release.sh" --app "$app" --require-unsigned --build-log "$out/archive.log"
if codesign --display "$app" > /dev/null 2>&1; then
    echo "FAIL archive: codesign reports a signature on an unsigned build" >&2
    exit 1
fi

# The tree must not have changed while building.
if [[ "$(git -C "$repo" rev-parse HEAD)" != "$commit" || -n "$(git -C "$repo" status --porcelain -- ios)" ]]; then
    echo "FAIL archive: ios/ or HEAD changed during the build; the archive does not match $commit" >&2
    exit 1
fi

version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Info.plist")"
build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Info.plist")"
zip_name="Reef-$version-$build-unsigned-${commit:0:12}.xcarchive.zip"
ditto -c -k --keepParent "$out/Reef.xcarchive" "$out/$zip_name"

evidence_args=()
for path in "${evidence[@]+"${evidence[@]}"}"; do
    evidence_args+=(--evidence "$path")
done
python3 -I "$scripts/release_checks.py" manifest --out-dir "$out" --source-commit "$commit" --branch "$branch" \
    --xcode "$(xcodebuild -version | tr '\n' ' ' | sed 's/ $//')" \
    --sdk "$(xcrun --sdk iphoneos --show-sdk-version)" \
    --swift "$(xcrun swift --version 2>/dev/null | head -n 1)" \
    --command "$command_text" "${evidence_args[@]+"${evidence_args[@]}"}"

(cd "$out" && shasum -a 256 "$zip_name" archive.log manifest.json > SHA256SUMS && shasum -a 256 -c SHA256SUMS)
echo "unsigned archive: OK"
echo "  folder:   $out"
echo "  zip:      $out/$zip_name"
echo "  manifest: $out/manifest.json"
echo "  sums:     $out/SHA256SUMS"
echo "NOT an installable IPA: unsigned (CODE_SIGNING_ALLOWED=NO), no provisioning profile."
