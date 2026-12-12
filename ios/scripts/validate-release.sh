#!/bin/bash
# Validates the Reef release inputs: the exact Xcode, the source commit and dirty policy, the Release build settings,
# Info.plist policy and dependencies (release_checks.py project); optionally a built app and its build log.
# Read-only: builds nothing, signs nothing, publishes nothing. Apple command-line tools and Python stdlib only.
set -euo pipefail

usage() {
    cat >&2 <<'EOF'
usage: validate-release.sh [--allow-dirty] [--require-xcode VERSION] [--app PATH] [--require-unsigned]
                           [--build-log PATH]
  --allow-dirty       report uncommitted ios/ changes instead of failing (never for a release artifact)
  --require-xcode     exact `xcodebuild -version` to require (default 26.6)
  --app               also check a built Reef.app (device build)
  --require-unsigned  with --app: fail if the app is signed
  --build-log         also check the Release build log (optimized, no DEBUG)
EOF
    exit 2
}

allow_dirty=0
require_xcode="26.6"
app=""
require_unsigned=0
build_log=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --allow-dirty) allow_dirty=1; shift ;;
        --require-unsigned) require_unsigned=1; shift ;;
        --require-xcode|--app|--build-log)
            [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || { echo "error: $1 needs a value" >&2; usage; }
            case "$1" in
                --require-xcode) require_xcode="$2" ;;
                --app) app="$2" ;;
                --build-log) build_log="$2" ;;
            esac
            shift 2 ;;
        -h|--help) usage ;;
        *) echo "error: unknown argument: $1" >&2; usage ;;
    esac
done
if [[ $require_unsigned -eq 1 && -z "$app" ]]; then
    echo "error: --require-unsigned needs --app" >&2
    usage
fi

ios_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
checks="$ios_dir/scripts/release_checks.py"
repo="$(git -C "$ios_dir" rev-parse --show-toplevel)"

# Exact toolchain: fail visibly, never fall back to another Xcode.
# Capture the output once and split it in-shell: `xcodebuild -version | head` can SIGPIPE xcodebuild under pipefail.
xcode_output="$(xcodebuild -version)" || {
    echo "FAIL toolchain: xcodebuild -version failed ($(xcode-select -p))" >&2
    exit 1
}
xcode_version="${xcode_output%%$'\n'*}"
xcode_build="${xcode_output##*$'\n'}"
if [[ "$xcode_version" != "Xcode $require_xcode" ]]; then
    echo "FAIL toolchain: need Xcode $require_xcode, found '$xcode_version' ($(xcode-select -p))" >&2
    exit 1
fi
echo "OK toolchain: $xcode_version ($xcode_build)"

# Source: the commit the build comes from; uncommitted ios/ changes make it unreproducible.
commit="$(git -C "$repo" rev-parse HEAD)"
dirty="$(git -C "$repo" status --porcelain --untracked-files=all -- ios)"
if [[ -n "$dirty" ]]; then
    if [[ $allow_dirty -eq 1 ]]; then
        echo "WARN source: $commit with uncommitted ios/ changes (allowed for validation only):"
        printf '%s\n' "$dirty" | sed 's/^/  /'
    else
        echo "FAIL source: uncommitted ios/ changes; commit first (or --allow-dirty to only validate):" >&2
        printf '%s\n' "$dirty" | sed 's/^/  /' >&2
        exit 1
    fi
else
    echo "OK source: $commit, ios/ clean"
fi

scratch="$(mktemp -d "${TMPDIR:-/tmp}/reef-release-validate.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
(cd "$ios_dir" && xcodebuild -project Reef.xcodeproj -target Reef -configuration Release -sdk iphoneos \
    -showBuildSettings -json) > "$scratch/settings.json" 2> "$scratch/settings.err" || {
    cat "$scratch/settings.err" >&2
    echo "FAIL project: xcodebuild -showBuildSettings failed" >&2
    exit 1
}
python3 -I "$checks" project --settings-json "$scratch/settings.json" --ios-dir "$ios_dir"

if [[ -n "$app" ]]; then
    unsigned_flag=()
    [[ $require_unsigned -eq 1 ]] && unsigned_flag=(--require-unsigned)
    python3 -I "$checks" app --app "$app" "${unsigned_flag[@]+"${unsigned_flag[@]}"}"
fi
if [[ -n "$build_log" ]]; then
    python3 -I "$checks" build-log --log "$build_log"
fi
echo "release validation: OK"
