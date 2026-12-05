"""The worker's edit step from the no-mistakes brief: insert a Decisions section
directly after the body's `## What Changed` section (at the top if there is none),
changing nothing else. Reads and writes the file as raw bytes."""
import sys

path, section_path = sys.argv[1], sys.argv[2]
body = open(path, "rb").read().decode()
section = open(section_path, "rb").read().decode().rstrip("\n") + "\n\n"
lines = body.split("\n")
start = next((i for i, l in enumerate(lines) if l == "## What Changed"), None)
if start is None:
    new = section + body
else:
    nxt = next((i for i in range(start + 1, len(lines)) if lines[i].startswith("## ")), None)
    if nxt is None:
        new = body + ("" if body.endswith("\n") else "\n") + "\n" + section.rstrip("\n")
    else:
        offset = sum(len(l) + 1 for l in lines[:nxt])
        new = body[:offset] + section + body[offset:]
open(path, "wb").write(new.encode())
