#!/bin/bash
set -euo pipefail
# Export only deliberately named synthetic scenes. Never publish a result bundle,
# inspector hierarchy, crash log, system snapshot, or automatic failure capture.
xcrun xcresulttool export attachments --path build-artifacts/Native.xcresult \
  --output-path build-artifacts/attachments
python3 -I -B - <<'PY'
import json, re, shutil
from pathlib import Path
source = Path("build-artifacts/attachments")
target = Path("build-artifacts/screens")
target.mkdir(exist_ok=True)
# Count only files copied from this run's manifest, never stale local exports.
actual = set()

def visit(value):
    if isinstance(value, list):
        for child in value:
            visit(child)
    if not isinstance(value, dict):
        return
    name = value.get("suggestedHumanReadableName") or value.get("name") or ""
    if "exportedFileName" in value:
        fields = sorted(k for k in value if re.fullmatch("[a-zA-Z0-9_]+", k))
        print("Attachment fields", fields)
        if re.fullmatch(r"MusePad-[A-Za-z.-]+[0-9_. -]*", name):
            print("Named sample attachment", name)
    match = re.search(r"(MusePad-(?:landscape|portrait)-(?:room|widgets|sample|settings|setup))(?=[_. -]|$)", name)
    if match and "exportedFileName" in value:
        path = source / Path(value["exportedFileName"]).name
        if path.is_file() and path.read_bytes()[:8] == bytes.fromhex("89504e470d0a1a0a"):
            shutil.copyfile(path, target / (match[1] + ".png"))
            actual.add(match[1])
    for child in value.values():
        visit(child)

visit(json.loads((source / "manifest.json").read_text()))
expected = {f"MusePad-{orientation}-{scene}"
            for orientation in ("portrait", "landscape")
            for scene in ("room", "widgets", "sample", "settings", "setup")}
print("Exported MusePad screens", sorted(actual))
if expected - actual:
    raise SystemExit("Missing expected sample captures " + str(sorted(expected - actual)))
for orientation in ("portrait", "landscape"):
    for scenes in (("room", "widgets", "sample"), ("settings", "setup")):
        size = sum((target / f"MusePad-{orientation}-{scene}.png").stat().st_size for scene in scenes)
        print(f"{orientation} {','.join(scenes)} PNG total before archiving: {size / 1048576:.2f} MiB")
PY
