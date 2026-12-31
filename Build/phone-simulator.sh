#!/bin/bash
set -euo pipefail
# Run from the project root with Xcode 16 or later.
mkdir -p build-artifacts
sdk=$(xcrun --sdk iphonesimulator --show-sdk-version)
xcrun simctl list devices available -j >build-artifacts/phone-devices.json
device=$(python3 -I -B - "$sdk" <<'PY'
import json, sys

limit = tuple(map(int, sys.argv[1].split(".")[:2]))
with open("build-artifacts/phone-devices.json") as inventory:
    runtimes = json.load(inventory)["devices"]
phones = []
for runtime, devices in runtimes.items():
    fields = runtime.partition(".iOS-")[2].split("-")
    if not all(field.isdigit() for field in fields):
        continue
    version = tuple(map(int, fields))
    if not (17,) <= version[:2] <= limit:
        continue
    for candidate in devices:
        kind = candidate.get("deviceTypeIdentifier") or ""
        family = kind.partition(".SimDeviceType.")[2] or kind or candidate["name"]
        if candidate.get("isAvailable") and family.startswith("iPhone"):
            phones.append((version, candidate.get("state") == "Booted", candidate["udid"]))
if not phones:
    raise SystemExit(f"No available iPhone simulator for iOS 17 or later compatible with SDK {sys.argv[1]}.")
version, _, udid = max(phones)
print("Selected iPhone on iOS", ".".join(map(str, version)), file=sys.stderr)
print(udid)
PY
)

# Keep the simulator build and diagnostics separate from both device builds
# and the iPad run. Xcode boots the selected iPhone for the hosted test.
result=build-artifacts/Phone.xcresult
if [[ -e "$result" ]]; then
  result="build-artifacts/Phone-$(date +%Y%m%d-%H%M%S)-$$.xcresult"
fi
xcodebuild test -project Companion/MusePadPhone.xcodeproj -scheme MusePadPhoneTests \
  -configuration Debug -destination "platform=iOS Simulator,id=$device" \
  -parallel-testing-enabled NO -derivedDataPath build-artifacts/PhoneTestDerivedData \
  -resultBundlePath "$result"
xcrun xcresulttool get test-results summary --path "$result" >build-artifacts/phone-summary.json
python3 -I -B - <<'PY'
import json

with open("build-artifacts/phone-summary.json") as report:
    summary = json.load(report)
total = summary["totalTestCount"]
# Four image, three picker and twenty-two phone-session tests.
# Session tests include cancellation before the first read and stopping count sharing mid-read.
if total < 29 or summary["skippedTests"] or summary["passedTests"] != total:
    raise SystemExit(f"Expected at least 29 successful iPhone tests with no skips, "
                     f"found {summary['passedTests']} passed and {summary['skippedTests']} skipped out of {total}.")
print(f"All {total} iPhone tests passed.")
PY
echo "iPhone simulator verification finished after ${SECONDS}s"
