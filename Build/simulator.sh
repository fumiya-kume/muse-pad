#!/bin/bash
set -euo pipefail
mkdir -p build-artifacts
xcodebuild -version
xcrun --sdk iphonesimulator --show-sdk-version >build-artifacts/sdk.txt
xcrun simctl list devices available -j >build-artifacts/devices.json
device=$(python3 - <<'PY'
import json
devices = json.load(open("build-artifacts/devices.json"))["devices"]
maximum = tuple(int(field) for field in open("build-artifacts/sdk.txt").read().strip().split(".")[:2])
eligible = []
for runtime, entries in devices.items():
    if ".iOS-" not in runtime:
        continue
    version = tuple(int(p) for p in runtime.split(".iOS-")[1].split("-"))
    for item in entries:
        if (17,) <= version[:2] <= maximum and item["name"].startswith("iPad") and item.get("isAvailable"):
            eligible.append((version, "11-inch" in item["name"], "Air" in item["name"], item["udid"]))
if not eligible:
    raise SystemExit("No available iPadOS 17 or later simulator")
print(max(eligible)[-1])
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
