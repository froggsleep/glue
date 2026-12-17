#!/bin/bash
# Sign inside out, including Sparkle's standalone Autoupdate helper.
set -euo pipefail
app=$1
identity=$2
options=(--force --sign "$identity")
if [[ "$identity" == "Developer ID Application: "* ]]; then
  options+=(--options runtime --timestamp)
fi
if [[ -n "${3:-}" ]]; then options+=(--keychain "$3"); fi
while IFS= read -r -d '' file; do
  if file -b "$file" | grep -q 'Mach-O'; then
    codesign "${options[@]}" "$file"
  fi
done < <(find "$app/Contents/Frameworks" -type f -print0)
while IFS= read -r -d '' bundle; do
  codesign "${options[@]}" "$bundle"
done < <(find "$app/Contents/Frameworks" -depth -type d \( -name '*.xpc' -o -name '*.app' -o -name '*.framework' \) -print0)
codesign "${options[@]}" "$app"
codesign --verify --deep --strict "$app"
