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
xcrun simctl bootstatus "$device" -b
xcodebuild test -project MusePad.xcodeproj -scheme MusePad -configuration Debug \
  -destination "platform=iOS Simulator,id=$device" -parallel-testing-enabled NO \
  -derivedDataPath build-artifacts/DerivedData -resultBundlePath build-artifacts/Native.xcresult
