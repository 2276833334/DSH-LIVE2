"""Rebrand the Android string resources' user-visible text to DSH-LIVE.

Only the *text nodes* of `<string>` elements are rewritten: element names, the
`name="..."` attribute, XML entities and format specifiers stay exactly as they
are. That keeps resource ids stable, so no Kotlin lookup and no test that reads
`R.string.*` by name can break.

Usage: python tool/rebrand_android_strings.py [--check]
"""

import glob
import io
import os
import re
import sys

RES = os.path.join(
    os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
    "android", "app", "src", "main", "res",
)

# The full brand as written today, in the shapes the resources use it.
OLD = re.compile(r"DSH[ -]?[Gg][Oo]")
NEW = "DSH-LIVE"

# A text node: everything between a '>' and the next '<'.
TEXT = re.compile(r">([^<>]*)<")


def main():
    check = "--check" in sys.argv
    files = 0
    lines = 0
    for path in sorted(glob.glob(os.path.join(RES, "values*", "*.xml"))):
        raw = io.open(path, encoding="utf-8").read()
        if not OLD.search(raw):
            continue

        def rewrite(match):
            return ">" + OLD.sub(NEW, match.group(1)) + "<"

        updated = TEXT.sub(rewrite, raw)
        if updated == raw:
            continue
        lines += sum(
            1 for a, b in zip(raw.split("\n"), updated.split("\n")) if a != b
        )
        files += 1
        if not check:
            io.open(path, "w", encoding="utf-8", newline="\n").write(updated)
        print(("would change " if check else "changed ") + os.path.basename(os.path.dirname(path)) + "/" + os.path.basename(path))

    print(f"{'would change' if check else 'changed'} {files} files, {lines} lines")


if __name__ == "__main__":
    main()
