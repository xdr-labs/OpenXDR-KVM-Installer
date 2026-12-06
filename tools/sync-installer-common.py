#!/usr/bin/env python3
"""Embed canonical shared helpers and read-only validation in standalone installers."""
from pathlib import Path
import argparse
import re

ROOT = Path(__file__).resolve().parents[1]
PROFILES = {
    "DP-Installer.sh": "dp",
    "AIO-Sensor-Installer.sh": "aio-sensor",
    "Sensor-Installer.sh": "sensor",
}
SOURCES = (
    ("lib/installer-common.sh", "# BEGIN GENERATED INSTALLER COMMON\n", "# END GENERATED INSTALLER COMMON\n"),
    ("lib/installer-validation.sh", "# BEGIN GENERATED INSTALLER VALIDATION\n", "# END GENERATED INSTALLER VALIDATION\n"),
)

parser = argparse.ArgumentParser()
parser.add_argument("--check", action="store_true")
args = parser.parse_args()

parts = []
names = []
for path, begin, end in SOURCES:
    content = (ROOT / path).read_text()
    assert content.startswith("#!/usr/bin/env bash\n"), path
    definitions = re.findall(r"^([a-zA-Z_][a-zA-Z0-9_]*)\(\) \{$", content, re.M)
    assert len(set(definitions)) == len(definitions), path
    names.extend(definitions)
    parts.append(begin + content.rstrip("\n") + "\n" + end)

assert len(names) == len(set(names)), "Function collision between canonical sources"
marker = "NUM_STEPS=${#STEP_IDS[@]}\n"
for filename, profile in PROFILES.items():
    path = ROOT / filename
    script = original = path.read_text()

    # Remove only previously generated blocks; no external source is required at runtime.
    for _, begin, end in SOURCES:
        if begin in script:
            assert script.count(begin) == 1 and script.count(end) == 1, filename
            a = script.index(begin)
            b = script.index(end, a) + len(end)
            if a > 0 and script[a - 1] == "\n":
                a -= 1
            script = script[:a] + script[b:]

    # Keep old function names callable but replace implementations with common source.
    # Existing non-shared STEP bodies and persistent state formats are unchanged.
    for fn in names:
        match = re.search(r"^" + re.escape(fn) + r"\(\) \{$", script, re.M)
        if match:
            end_index = script.find("\n}\n", match.start())
            assert end_index >= 0, (filename, fn)
            script = script[:match.start()] + script[end_index + 3:]

    script = re.sub(r'(?m)^INSTALLER_PROFILE="(?:dp|aio-sensor|sensor)"\n', "", script)
    assert script.count(marker) == 1, filename
    at = script.index(marker) + len(marker)
    while at < len(script) and script[at] == "\n":
        script = script[:at] + script[at + 1:]
    embedded = '\nINSTALLER_PROFILE="' + profile + '"\n\n' + "\n".join(parts) + "\n"
    script = script.replace(marker, marker + embedded, 1)
    if args.check:
        if script != original:
            raise SystemExit("Generated installer drift: " + filename)
    else:
        path.write_text(script)

print(f"INSTALLER_SHARED_PARITY=PASS ({len(names)} functions, 3 standalone installers; shared validation)")
