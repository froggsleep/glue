# Releasing glue

## One-time setup

You need an Apple Developer Program membership to sign a release.

1. Create a **Developer ID Application** certificate and install it with its private
   key in the login keychain.
2. Run `xcrun notarytool store-credentials apple-notary` and follow its prompts.
   Export `GLUE_NOTARY_PROFILE=apple-notary` and
   `GLUE_DEVELOPER_ID="Developer ID Application: Your Name (TEAMID)"`.
3. Locate Sparkle's cached tools under `.build/artifacts/*/Sparkle/bin`.
   Run `generate_keys --account glue` once. Leave the private key in the login keychain
   and keep a backup in a secrets store. Commit only the printed public key in `Resources/sparkle-public-key.txt`.
   Alternatively, bundling accepts `GLUE_SPARKLE_PUBLIC_KEY`.
4. For publishing, authenticate `gh` with write access to the release repository.

glue runs outside the App Sandbox. It starts external CLI
processes without injecting code or loading their libraries. macOS asks for
Accessibility and screen capture permissions. Hardened runtime needs no exceptions
for these operations. Sparkle's helpers are signed inside out with the same
identity. Test permissions and child processes on a signed build before shipping.

## Each release

Write the user-facing changes under `## Next` in `RELEASE_NOTES.md`. Commit the changes,
then run `scripts/stamp-release-notes.sh <version>` to update the notes, version and skill.
The build number is the commit count plus 247. Use the full history of the main branch.
Both build scripts use `scripts/with-rust.sh` to build and link the Rust engine. Use an official Rust toolchain with its matching
standard library and check the link log for macOS deployment target warnings.
The release must have a higher build number than the preceding public release.
`release.sh` stops if a linked Rust crate is missing from `THIRD-PARTY-NOTICES.txt`. Update
the Sparkle and Rust standard library entries there when those versions change.

Run `scripts/release.sh --create-tag --publish` to build, sign, notarize, staple,
zip, sign the update, generate the appcast, tag HEAD, push that tag, and create the
GitHub Release. Alternatively, tag HEAD as `v$(cat VERSION)` first and omit
`--create-tag`. Artifacts are in `build/release/v<VERSION>/`. The build currently
targets the host architecture; build on Apple Silicon for an arm64 release.
The generated appcast advertises the archive's architecture.

Downloads and updates are served from reasonar.ai, which counts them. The app's
`SUFeedURL` is `https://reasonar.ai/glue/appcast.xml` and the appcast points at
`https://reasonar.ai/glue/download/glue-<VERSION>.zip`. After publishing, copy the zip to
`public/glue/download/`, the appcast to `public/glue/appcast.xml` and `release-notes.md` to
`public/glue/release-notes.md` in the reasonar site, where `reasonar.ai/glue/releases` shows
it, then point the `/glue/glue.zip` redirect in its `next.config.ts` at the new zip. The README
links to that redirect, so it doesn't change between releases. Deploy the site right after
the GitHub Release; until then, installed copies keep seeing the previous appcast.

By default Sparkle asks for access to the keychain. To sign from a secret manager, set
`GLUE_SIGN_FROM_STDIN=1` and pipe the base64 signing key as one line to the script. Keep
the matching public key in the app and the matching key pair in the signing Mac’s keychain.

Without `--publish`, the script still signs and notarizes (requiring network and
credentials), but stops before pushing the tag or uploading. Missing Developer ID
or notary profile variables stop preparation immediately before signing.
`--create-tag` may create a local tag even without `--publish`.

For an **offline rehearsal**, run `scripts/release.sh --unsigned`. It explicitly
allows a dirty, untagged checkout, uses cached SwiftPM artifacts, and creates an
ad-hoc signed `*-unsigned-unnotarized.zip` in a separate `unsigned/` directory.
It never accesses Sparkle keys or runs notarization, appcast signing, or publishing.
A development build cannot start the updater, with or without a public key.

Pass `--disable-keychain --disable-netrc` to SwiftPM to avoid a keychain prompt when it
downloads Sparkle.
For a standalone bundle rehearsal, set `GLUE_BIN_DIR` to a temporary directory
before running `scripts/bundle.sh` to avoid changing the installed CLI.

After the first public release, replace the placeholders in
`packaging/homebrew/glue.rb` with the released version and archive SHA-256, and
move the cask into a Homebrew tap.
