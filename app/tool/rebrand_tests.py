"""Rebrand the brand name inside Dart test expectations.

Only the brand's own spelling is touched (`DSH Go` / `DSH go` / `DSH-GO` in a
user-visible sentence). Everything that names a place on disk or a protocol is
left alone:

  Pictures/DSH Go     the gallery album (a folder on the phone)
  Movies/DSH Go       the video album
  Download/DSH-Go     the files folder
  下载/DSH-Go         the same folder, as the UI prints it
  DSHGO               the share-code file extension and the deep-link scheme
  dsh-go              internal paths, keys, hosts

Usage: python tool/rebrand_tests.py [--check]
"""

import glob
import io
import os
import re
import sys

ROOT = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "test")

BRAND = re.compile(r"DSH[ -][Gg][Oo](?![A-Za-z])")

KEEP = [
    "Pictures/DSH Go",
    "Movies/DSH Go",
    "Download/DSH-Go",
    "下载/DSH-Go",
]

NEW = "DSH-LIVE"


def protect(line):
    out = line
    for i, kept in enumerate(KEEP):
        out = out.replace(kept, f"\x00KEEP{i}\x00")
    return out


def restore(line):
    out = line
    for i, kept in enumerate(KEEP):
        out = out.replace(f"\x00KEEP{i}\x00", kept)
    return out


def main():
    check = "--check" in sys.argv
    files = 0
    lines = 0
    for path in sorted(glob.glob(os.path.join(ROOT, "**", "*.dart"), recursive=True)):
        raw = io.open(path, encoding="utf-8").read()
        changed = []
        for line in raw.split("\n"):
            guarded = protect(line)
            if BRAND.search(guarded):
                changed.append(restore(BRAND.sub(NEW, guarded)))
            else:
                changed.append(line)
        updated = "\n".join(changed)
        if updated == raw:
            continue
        files += 1
        lines += sum(1 for a, b in zip(raw.split("\n"), changed) if a != b)
        if not check:
            io.open(path, "w", encoding="utf-8", newline="\n").write(updated)
        print(("would change " if check else "changed ") + os.path.relpath(path, ROOT))

    print(f"{'would change' if check else 'changed'} {files} files, {lines} lines")


if __name__ == "__main__":
    main()
