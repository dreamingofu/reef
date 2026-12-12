#!/bin/bash
# Prints the UDID of the simulator to test on: the one named NAME of DEVICE_TYPE on the exact RUNTIME, created
# when missing (unless --no-create). Fails visibly when the runtime or device type is not installed or the name is
# ambiguous; never picks some other simulator. Only the UDID goes to stdout.
set -euo pipefail

usage() {
    cat >&2 <<'EOF'
usage: ci-simulator.sh --runtime NAME --device-type NAME [--name NAME] [--no-create]
  --runtime      exact runtime name, e.g. "iOS 26.5"
  --device-type  exact device type name, e.g. "iPhone 17e"
  --name         simulator name (default "Reef CI <device type>")
  --no-create    only look up an existing simulator
EOF
    exit 2
}

runtime=""
device_type=""
name=""
create=1
while [[ $# -gt 0 ]]; do
    case "$1" in
        --no-create) create=0; shift ;;
        --runtime|--device-type|--name)
            [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || { echo "error: $1 needs a value" >&2; usage; }
            case "$1" in
                --runtime) runtime="$2" ;;
                --device-type) device_type="$2" ;;
                --name) name="$2" ;;
            esac
            shift 2 ;;
        -h|--help) usage ;;
        *) echo "error: unknown argument: $1" >&2; usage ;;
    esac
done
[[ -n "$runtime" && -n "$device_type" ]] || { echo "error: --runtime and --device-type are required" >&2; usage; }
[[ -n "$name" ]] || name="Reef CI $device_type"

# Resolves "<runtime id> <device type id> <udid or ->" from simctl's JSON; exits 1 with what is installed.
resolve() {
    xcrun simctl list --json | python3 -I -c '
import json, sys
runtime, device_type, name = sys.argv[1:4]
data = json.load(sys.stdin)
runtimes = [r for r in data["runtimes"] if r.get("name") == runtime and r.get("isAvailable")]
if len(runtimes) != 1:
    available = sorted(r.get("name", "?") for r in data["runtimes"] if r.get("isAvailable"))
    sys.exit(f"FAIL simulator: runtime {runtime!r} not installed exactly once; available: {available}")
types = [t for t in data["devicetypes"] if t.get("name") == device_type]
if len(types) != 1:
    sys.exit(f"FAIL simulator: device type {device_type!r} not found")
runtime_id, type_id = runtimes[0]["identifier"], types[0]["identifier"]
matches = [d for d in data["devices"].get(runtime_id, [])
           if d.get("name") == name and d.get("isAvailable") and d.get("deviceTypeIdentifier") == type_id]
if len(matches) > 1:
    sys.exit(f"FAIL simulator: {len(matches)} simulators named {name!r}; refusing to guess: "
             + ", ".join(d["udid"] for d in matches))
print(runtime_id, type_id, matches[0]["udid"] if matches else "-")
' "$runtime" "$device_type" "$name"
}

resolved="$(resolve)"
read -r runtime_id type_id udid <<< "$resolved"
if [[ "$udid" == "-" ]]; then
    if [[ $create -eq 0 ]]; then
        echo "FAIL simulator: no '$name' ($device_type, $runtime) and --no-create given" >&2
        exit 1
    fi
    udid="$(xcrun simctl create "$name" "$type_id" "$runtime_id")"
    echo "created simulator '$name' ($device_type, $runtime): $udid" >&2
else
    echo "found simulator '$name' ($device_type, $runtime): $udid" >&2
fi
if [[ ! "$udid" =~ ^[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}$ ]]; then
    echo "FAIL simulator: not a UDID: '$udid'" >&2
    exit 1
fi
echo "$udid"
