#!/bin/bash
set -euo pipefail
# Export only deliberately named synthetic scenes. Never publish a result bundle,
# inspector hierarchy, crash log, system snapshot, or automatic failure capture.
xcrun xcresulttool export attachments --path build-artifacts/Native.xcresult \
  --output-path build-artifacts/attachments
python3 -I -B - <<'PY'
import json, re, shutil, stat
from collections import Counter
from pathlib import Path

source = Path("build-artifacts/attachments")
target = Path("build-artifacts/screens")
expected = {f"MusePad-{orientation}-{scene}"
            for orientation in ("portrait", "landscape")
            for scene in ("room", "widgets", "sample", "settings", "setup")}
# RoomJourney names each attachment with the .png extension. XCTest may
# append an ordinal and UUID before the exported type extension.
stem = "(?:" + "|".join(sorted(expected)) + ")"
uuid = r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"
sample = re.compile(rf"({stem})(?:\.png|(?:\.png)?_[0-9]+_{uuid}\.png)")

def attachments(value):
    if isinstance(value, dict):
        if "exportedFileName" in value:
            yield value
        value = value.values()
    elif not isinstance(value, list):
        return
    for child in value:
        yield from attachments(child)

def shape(text):
    # Record structure only if XCTest changes its suffix format. Never log
    # original attachment names, paths, UUID values or arbitrary metadata.
    parts = re.findall(rf"{uuid}|\.png|[0-9]+|[A-Za-z]+|.", text[:100], re.S)
    def mask(part):
        if part in (".png", ".", "_", "-", " "):
            return part
        if re.fullmatch(uuid, part):
            return "<uuid>"
        if part.isdigit():
            return f"<digits:{len(part)}>"
        if part.isalpha():
            return f"<letters:{len(part)}>"
        return "?"
    return "".join(map(mask, parts))

def exported_file(filename):
    if (not isinstance(filename, str) or not filename or filename in (".", "..")
            or Path(filename).name != filename or "\\" in filename or "\0" in filename):
        raise SystemExit("Invalid attachment file reference")
    path = source / filename
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode):
        raise SystemExit("Expected a regular attachment file")
    return path, (info.st_dev, info.st_ino)

def export():
    manifest = json.loads((source / "manifest.json").read_text())
    references = Counter()
    selected = {}
    unknown = set()
    for item in attachments(manifest):
        # Count every reference, including those from rejected diagnostics.
        path, identity = exported_file(item["exportedFileName"])
        references[identity] += 1
        name = item.get("suggestedHumanReadableName")
        if not isinstance(name, str):
            continue
        match = sample.fullmatch(name)
        if not match:
            known = re.search(stem, name)
            if known and len(unknown) < 4:
                unknown.add(shape(name[:known.start()]) + "<scene>" + shape(name[known.end():]))
            continue
        key = match[1]
        if item.get("isAssociatedWithFailure") is not False:
            raise SystemExit(f"Missing or unsafe failure status for {key}")
        if key in selected:
            raise SystemExit(f"Duplicate sample capture {key}")
        selected[key] = (path, identity)

    missing = expected - selected.keys()
    if missing:
        print("Unrecognized attachment name shapes", sorted(unknown))
        raise SystemExit("Missing expected sample captures " + str(sorted(missing)))
    for key, (path, identity) in selected.items():
        if references[identity] != 1:
            raise SystemExit(f"Shared attachment file for {key}")
        with path.open("rb") as stream:
            if stream.read(8) != bytes.fromhex("89504e470d0a1a0a"):
                raise SystemExit(f"Invalid PNG for {key}")

    # Start with a new directory only after the complete manifest passes.
    target.mkdir()
    for key, (path, _) in selected.items():
        shutil.copyfile(path, target / (key + ".png"))
    print("Exported MusePad screens", sorted(selected))

try:
    export()
except (OSError, ValueError):
    raise SystemExit("Could not read the attachment manifest or export the sample files") from None

for orientation in ("portrait", "landscape"):
    for scenes in (("room", "widgets", "sample"), ("settings", "setup")):
        size = sum((target / f"MusePad-{orientation}-{scene}.png").stat().st_size for scene in scenes)
        print(f"{orientation} {','.join(scenes)} PNG total before archiving: {size / 1048576:.2f} MiB")
PY
