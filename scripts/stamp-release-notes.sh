#!/bin/bash
# Stamp the notes, app version and bundled skill together.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $# == 1 ]] || { echo "Usage: $0 <version>, e.g. 0.1.1" >&2; exit 1; }
[[ -z "$(git status --porcelain)" ]] || { echo "Commit or stash local changes first." >&2; exit 1; }
python3 scripts/notes.py stamp "$1"
git add RELEASE_NOTES.md VERSION skills/glue/SKILL.md
git commit -q -m "Release notes for $1"
echo "glue $1 is stamped. Next: scripts/release.sh"
