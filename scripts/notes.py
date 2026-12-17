"""Extract the public notes or stamp the Next section for release."""
import re
import sys
from pathlib import Path

notes = Path("RELEASE_NOTES.md")
version = Path("VERSION")
skill = Path("skills/glue/SKILL.md")


def section(text, heading):
    parts = re.split(r"^## (.+)$", text, flags=re.M)
    names = parts[1::2]
    if names.count(heading) != 1:
        sys.exit(f"Expected one section for {heading} in {notes}")
    body = parts[2 + 2 * names.index(heading)].strip()
    if not body:
        sys.exit(f"Add release notes under ## {heading} in {notes}")
    return body


if len(sys.argv) != 3 or sys.argv[1] not in ("notes", "stamp"):
    sys.exit("usage: notes.py notes|stamp X.Y.Z")
target = sys.argv[2]
if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", target):
    sys.exit("Invalid version")
text = notes.read_text()
if sys.argv[1] == "notes":
    print(section(text, target))
else:
    section(text, "Next")
    if target in re.findall(r"^## (.+)$", text, re.M):
        sys.exit(f"{target} already has release notes")
    updated, count = re.subn(r'^  glue-version: "[^"]+"$', f'  glue-version: "{target}"',
                             skill.read_text(), flags=re.M)
    if count != 1:
        sys.exit("Expected one glue-version in the skill")
    notes.write_text(re.sub(r"^## Next$", f"## Next\n\n## {target}", text, flags=re.M))
    version.write_text(target + "\n")
    skill.write_text(updated)
