#!/bin/bash
set -euo pipefail
# Local use from the project root: bash Build/simulator.sh [auto|mini|pro13|a16]
model=${1-auto}
if (( $# > 1 )) || [[ "$model" != auto && "$model" != mini && "$model" != pro13 && "$model" != a16 ]]; then
  echo "Usage: bash Build/simulator.sh [auto|mini|pro13|a16]" >&2
  exit 2
fi
mkdir -p build-artifacts
xcodebuild -version
xcrun --sdk iphonesimulator --show-sdk-version >build-artifacts/sdk.txt
printf 'Runner architecture %s, iOS Simulator SDK %s\n' "$(uname -m)" "$(<build-artifacts/sdk.txt)"
printf 'Device SDK '
xcrun --sdk iphoneos --show-sdk-version
xcrun simctl list devices available -j >build-artifacts/devices.json
device=$(python3 -I -B - "$model" <<'PY'
import json, re, sys

requested = sys.argv[1]
kinds = {"auto": "iPad", "mini": "iPad mini", "pro13": "iPad Pro 13-inch", "a16": "iPad (A16)"}
devices = json.load(open("build-artifacts/devices.json"))["devices"]
sdk = open("build-artifacts/sdk.txt").read().strip()
maximum = tuple(int(field) for field in sdk.split(".")[:2])
eligible = []
for runtime, entries in devices.items():
    fields = runtime.partition(".iOS-")[2].split("-")
    if not all(field.isdigit() for field in fields):
        continue
    version = tuple(map(int, fields))
    if not (17,) <= version[:2] <= maximum:
        continue
    for item in entries:
        if not item.get("isAvailable"):
            continue
        name = item["name"]
        # Prefer the hardware type over a locally renamed simulator. Older
        # inventories without a type identifier use the standard device name.
        identifier = item.get("deviceTypeIdentifier") or ""
        hardware = identifier.partition(".SimDeviceType.")[2] or identifier or name
        words = re.findall(r"[a-z]+|[0-9]+", hardware.lower())
        if requested == "mini" and words[:2] != ["ipad", "mini"]:
            continue
        if requested == "pro13" and words[:4] != ["ipad", "pro", "13", "inch"]:
            continue
        # Match the complete base model (iPad-A16 or iPad (A16)).
        # A chip name in a different model or a custom suffix is insufficient.
        if requested == "a16" and not re.fullmatch(r"ipad[ -]+(?:a16|\(a16\))-?", hardware.lower()):
            continue
        if requested == "auto" and not name.startswith("iPad"):
            continue
        # Preserve the automatic runtime, size, family and UDID tie-breakers.
        rank = (version, "11-inch" in name, "Air" in name, item["udid"])
        eligible.append((rank, hardware))
if not eligible:
    raise SystemExit(f"No available {kinds[requested]} simulator for iPadOS 17 or later "
                     f"compatible with the selected Xcode SDK {sdk} (requested {requested}).")
rank, hardware = max(eligible, key=lambda candidate: candidate[0])
label = re.sub(r"[^A-Za-z0-9 ().]+", " ", hardware).strip()[:100]
label = re.sub(r"([0-9]) inch\b", r"\1-inch", label)
runtime = ".".join(map(str, rank[0]))
print(f"Selected simulator ({requested}): {label} on iPadOS {runtime}", file=sys.stderr)
print(rank[-1])
PY
)
# Compiling for the selected simulator can overlap its first boot. Keep the
# compiler's exit status and wait for a real boot before handing off to XCTest.
destination=(-project MusePad.xcodeproj -scheme MusePad -configuration Debug
  -destination "platform=iOS Simulator,id=$device" -parallel-testing-enabled NO
  -derivedDataPath build-artifacts/DerivedData)
boot_log=build-artifacts/boot.log
xcrun simctl bootstatus "$device" -b >"$boot_log" 2>&1 &
boot=$!
stop_boot_waiter() {
  if [[ -n "$boot" ]]; then
    kill "$boot" 2>/dev/null || true
  fi
}
trap stop_boot_waiter EXIT
echo "Building MusePad and its test bundles while the selected iPad starts"
xcodebuild build-for-testing "${destination[@]}"
echo "Simulator compilation finished after ${SECONDS}s"
if ! wait "$boot"; then
  boot=""
  tail -n 15 "$boot_log"
  echo "::error::The selected iPad simulator failed to boot"
  exit 1
fi
boot=""
echo "iPad ready after ${SECONDS}s. Running the compiled unit and UI tests"
xcodebuild test-without-building "${destination[@]}" -resultBundlePath build-artifacts/Native.xcresult
