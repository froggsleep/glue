#!/bin/bash
# Default: prepare a notarized release, but do not upload it. --unsigned is offline.
set -euo pipefail
cd "$(dirname "$0")/.."
publish=false
unsigned=false
create_tag=false
for arg in "$@"; do
  case "$arg" in
    --publish) publish=true ;;
    --unsigned) unsigned=true ;;
    --create-tag) create_tag=true ;;
    *) echo "Usage: $0 [--publish] [--unsigned] [--create-tag]" >&2; exit 1 ;;
  esac
done
if $unsigned && { $publish || $create_tag; }; then
  echo "--unsigned cannot publish or create a release tag." >&2
  exit 1
fi
if ! $unsigned && [[ "${GLUE_SIGN_FROM_STDIN:-0}" == 1 ]]; then
  IFS= read -r signing_key
  [[ -n "$signing_key" ]] || exit 1
fi
version=$(cat VERSION)
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Invalid VERSION" >&2; exit 1; }
tag="v$version"
# Public notes come only from RELEASE_NOTES.md; an unsigned rehearsal may skip them.
if ! notes=$(python3 scripts/notes.py notes "$version"); then
  $unsigned || { echo "Write '## Next', then run scripts/stamp-release-notes.sh <version>." >&2; exit 1; }
fi
if $unsigned; then
  echo "Unsigned rehearsal: dirty trees and missing tags are allowed; nothing will be published."
else
  [[ -z "$(git status --porcelain)" ]] || { echo "Release requires a clean working tree." >&2; exit 1; }
  [[ "$(git rev-parse --is-shallow-repository)" == false ]] || { echo "Release requires full git history for its build number." >&2; exit 1; }
  if git rev-parse --verify "refs/tags/$tag" >/dev/null 2>&1; then
    [[ "$(git rev-list -n 1 "$tag")" == "$(git rev-parse HEAD)" ]] || { echo "$tag must point to HEAD." >&2; exit 1; }
  elif ! $create_tag; then
    echo "Tag HEAD with $tag, or pass --create-tag." >&2
    exit 1
  fi
fi
# The app must carry the license text of every Rust crate it links.
crates=$(cargo tree --manifest-path RustCore/Cargo.toml --locked -e normal --prefix none -f '{p}')
while read -r name crate_version _; do
  [[ "$name" == glue_core ]] || grep -qxF "$name ${crate_version#v}" THIRD-PARTY-NOTICES.txt \
    || { echo "Add $name ${crate_version#v} to THIRD-PARTY-NOTICES.txt." >&2; exit 1; }
done <<< "$crates"
# Do not embed the builder's home directory in Rust panic messages.
export RUSTFLAGS="${RUSTFLAGS:-} --remap-path-prefix=$HOME=/home/builder --remap-path-prefix=$PWD=/src/glue"
scripts/with-rust.sh swift build -c release --disable-keychain --disable-netrc --skip-update
# Release preparation never changes the installed CLI.
export GLUE_BIN_DIR="$PWD/build/release-bin"
scripts/bundle.sh --skip-build --defer-signing
app=build/glue.app
# Swift's link map includes absolute source and object paths. Remove debug
# symbols from the staged copy before signing. Keep the original for debugging.
xcrun strip -S "$app/Contents/MacOS/glue"
if LC_ALL=C grep -aFq -e "$HOME/" -e "$PWD/" "$app/Contents/MacOS/glue"; then
  echo "The release binary still contains a local build path." >&2
  exit 1
fi
out="$PWD/build/release/$tag"
if $unsigned; then out="$out/unsigned"; fi
mkdir -p "$out"
# Avoid stale output being mistaken for this invocation's release.
rm -f "$out/appcast.xml" "$out/glue-$version.zip" "$out/glue-$version-unsigned-unnotarized.zip"
if $unsigned; then
  scripts/sign-app.sh "$app" -
  zip="$out/glue-$version-unsigned-unnotarized.zip"
  ditto -c -k --keepParent "$app" "$zip"
  echo "Created $zip (ad-hoc signed, unnotarized; updater disabled)."
  echo "Stopped before Sparkle sign_update / generate_appcast: unsigned rehearsal is not an update."
  echo "No keys accessed, notarization submitted, or assets uploaded."
  exit 0
fi
missing=()
[[ -n "${GLUE_DEVELOPER_ID:-}" ]] || missing+=(GLUE_DEVELOPER_ID)
[[ -n "${GLUE_NOTARY_PROFILE:-}" ]] || missing+=(GLUE_NOTARY_PROFILE)
if (( ${#missing[@]} )); then
  echo "Stopped before signing. Missing: ${missing[*]}. Use --unsigned for an offline zip." >&2
  exit 1
fi
[[ "$GLUE_DEVELOPER_ID" == "Developer ID Application: "* ]] || { echo "GLUE_DEVELOPER_ID must be a Developer ID Application identity." >&2; exit 1; }
plutil -extract SUPublicEDKey raw "$app/Contents/Info.plist" >/dev/null 2>&1 || {
  echo "Set GLUE_SPARKLE_PUBLIC_KEY or commit Resources/sparkle-public-key.txt before signing." >&2
  exit 1
}
sparkle_bin=$(find .build/artifacts -type f -path '*/Sparkle/bin/generate_appcast' -print -quit)
[[ -n "$sparkle_bin" ]] || { echo "Cached Sparkle tools are missing." >&2; exit 1; }
sparkle_bin=$(dirname "$sparkle_bin")
# glue has its own update key, kept in the login keychain under the account "glue".
[[ "$("$sparkle_bin/generate_keys" --account glue -p)" == "$(plutil -extract SUPublicEDKey raw "$app/Contents/Info.plist")" ]] || {
  echo "The app's public key does not match the keychain's glue update key." >&2
  exit 1
}
scripts/sign-app.sh "$app" "$GLUE_DEVELOPER_ID"
notary_zip="$out/notary-submission.zip"
ditto -c -k --keepParent "$app" "$notary_zip"
xcrun notarytool submit "$notary_zip" --keychain-profile "$GLUE_NOTARY_PROFILE" --wait
xcrun stapler staple "$app"
xcrun stapler validate "$app"
rm "$notary_zip"
zip="$out/glue-$version.zip"
ditto -c -k --keepParent "$app" "$zip"
# Optional noninteractive signing. Keep the secret out of argv and off disk.
if [[ "${GLUE_SIGN_FROM_STDIN:-0}" == 1 ]]; then
  printf '%s' "$signing_key" | "$sparkle_bin/sign_update" --ed-key-file - "$zip" >/dev/null
  printf '%s' "$signing_key" | "$sparkle_bin/generate_appcast" --ed-key-file - --download-url-prefix "https://reasonar.ai/glue/download/" "$out"
  unset signing_key
else
  "$sparkle_bin/sign_update" --account glue "$zip" >/dev/null
  "$sparkle_bin/generate_appcast" --account glue --download-url-prefix "https://reasonar.ai/glue/download/" "$out"
fi
[[ -s "$out/appcast.xml" ]] || { echo "Sparkle did not produce appcast.xml." >&2; exit 1; }
cp RELEASE_NOTES.md "$out/release-notes.md"  # reasonar.ai/glue/releases reads this copy
if $create_tag && ! git rev-parse --verify "refs/tags/$tag" >/dev/null 2>&1; then
  git tag "$tag" HEAD
fi
echo "Prepared uploads:"
printf '  %s\n' "$zip" "$out/appcast.xml" "$out/release-notes.md"
if $publish; then
  # Push the exact locally verified tag, rather than letting GitHub tag the default branch.
  git push origin "refs/tags/$tag:refs/tags/$tag"
  gh release create "$tag" --repo froggsleep/glue --verify-tag --title "glue $version" --notes "$notes" "$zip" "$out/appcast.xml"
  if [[ -n "${REASONAR_RELEASE:-}" ]]; then
    previous=$(git describe --tags --abbrev=0 --match 'v*' "$tag^" 2>/dev/null || true)
    python3 "$REASONAR_RELEASE" row --product glue --version "$version" --commits "${previous:+$previous..}$tag" \
      --notes-section "$version" --link "https://github.com/froggsleep/glue/releases/tag/$tag" \
      || echo "The release is live, but the optional release log failed." >&2
  fi
else
  echo "Dry run: stopped before tag push and gh release create. Pass --publish to upload."
fi
