"""Rewrite user-visible occurrences of the old brand in the l10n parts.

Only JSON string *values* are touched (including the nested strings of plural and
select blocks). Keys, `@key` metadata blocks and placeholders are left exactly as
they are, which is what the施工单 requires: the ARB key names must not change.

Usage: python tool/rebrand_l10n.py [--check]
  --check  report what would change, write nothing
"""

import glob
import io
import json
import os
import re
import sys

PARTS = os.path.join(
    os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "lib", "l10n", "parts"
)

OLD = re.compile(r"DSH[ -]?[Gg][Oo]|DSH GO")
NEW = "DSH-LIVE"


def rebrand(value):
    """The value with every user-visible brand mention replaced."""
    if isinstance(value, str):
        return OLD.sub(NEW, value)
    if isinstance(value, dict):
        return {key: rebrand(sub) for key, sub in value.items()}
    if isinstance(value, list):
        return [rebrand(item) for item in value]
    return value


def main():
    check = "--check" in sys.argv
    changed_files = 0
    changed_values = 0

    for path in sorted(glob.glob(os.path.join(PARTS, "*.arb"))):
        raw = io.open(path, encoding="utf-8").read()
        if not OLD.search(raw):
            continue
        data = json.loads(raw)
        out = {}
        for key, value in data.items():
            # "@key" blocks are metadata (placeholders, descriptions): leave them.
            if key.startswith("@"):
                out[key] = value
                continue
            new_value = rebrand(value)
            if new_value != value:
                changed_values += 1
            out[key] = new_value

        if check:
            print(f"would change {os.path.basename(path)}")
            changed_files += 1
            continue

        # Same formatting the merge script writes: 2-space indent, trailing newline.
        io.open(path, "w", encoding="utf-8", newline="\n").write(
            json.dumps(out, ensure_ascii=False, indent=2) + "\n"
        )
        changed_files += 1

    print(f"{'would change' if check else 'changed'} {changed_files} files, {changed_values} values")


if __name__ == "__main__":
    main()
