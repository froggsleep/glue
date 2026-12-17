#!/bin/sh
# Build glue.app so the Accessibility grant sticks to one app instead of the terminal.
set -eu
cd "$(dirname "$0")/.."
SKIP_BUILD=false
DEFER_SIGNING=false
AD_HOC=false
for arg in "$@"; do
  case "$arg" in
    --skip-build) SKIP_BUILD=true ;;
    --defer-signing) DEFER_SIGNING=true ;;
    --unsigned) AD_HOC=true ;;
    *) echo "Unknown option: $arg" >&2; exit 1 ;;
  esac
done
if ! $SKIP_BUILD; then
  # Without these SwiftPM can wait on a keychain prompt for github.com credentials it does not need.
  scripts/with-rust.sh swift build -c release --disable-keychain --disable-netrc --skip-update
fi
VERSION=$(cat VERSION)
case "$VERSION" in
  ""|*[!0-9.]*) echo "VERSION must be a dotted numeric version" >&2; exit 1 ;;
esac
# The offset keeps build numbers above earlier releases, so updates install in order.
COUNT=$(git rev-list --count HEAD)
BUILD=$((COUNT + 247))
if ! nm -gU .build/release/glue | grep -q ' _gc_prepare$'; then
  echo "Missing Rust panel engine. Rebuild with scripts/with-rust.sh." >&2
  exit 1
fi
SPARKLE=$(find .build/artifacts -type d -path '*/macos-arm64_x86_64/Sparkle.framework' -print -quit)
[ -n "$SPARKLE" ] || { echo "Build first: cached Sparkle.framework is missing" >&2; exit 1; }
APP=build/glue.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
ditto "$SPARKLE" "$APP/Contents/Frameworks/Sparkle.framework"
cp .build/release/glue "$APP/Contents/MacOS/glue"
cp skills/glue/SKILL.md "$APP/Contents/Resources/SKILL.md"
cp LICENSE THIRD-PARTY-NOTICES.txt "$APP/Contents/Resources/"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp Resources/MenuBarIcon.png Resources/MenuBarIcon@2x.png "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>ai.reasonar.glue</string>
  <key>CFBundleName</key><string>glue</string>
  <key>CFBundleDisplayName</key><string>glue</string>
  <key>CFBundleExecutable</key><string>glue</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD</string>
  <key>SUFeedURL</key><string>https://reasonar.ai/glue/appcast.xml</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSUIElement</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>glue listens while you dictate a question into the panel.</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>glue turns what you dictate into text for the panel.</string>
</dict>
</plist>
PLIST
PUBLIC_KEY="${GLUE_SPARKLE_PUBLIC_KEY:-}"
if [ -z "$PUBLIC_KEY" ] && [ -f Resources/sparkle-public-key.txt ]; then
  PUBLIC_KEY=$(cat Resources/sparkle-public-key.txt)
fi
if [ -n "$PUBLIC_KEY" ]; then
  if ! printf '%s' "$PUBLIC_KEY" | LC_ALL=C grep -Eq '^[A-Za-z0-9+/]{43}=$'; then
    echo "Sparkle public key must be a base64-encoded 32-byte Ed25519 key." >&2
    exit 1
  fi
  plutil -insert SUPublicEDKey -string "$PUBLIC_KEY" "$APP/Contents/Info.plist"
fi
# A stable local identity lets privacy grants survive rebuilds, but only grants made while the app
# carried that identity: macOS pins each grant to the signature it saw. A grant made for an ad-hoc
# build stays pinned to that one build and has to be reset once. release.sh signs separately.
KEYCHAIN="$HOME/Library/Keychains/glue-signing.keychain-db"
if ! $DEFER_SIGNING; then
  if ! $AD_HOC && [ -f "$KEYCHAIN" ] && security find-identity -p codesigning "$KEYCHAIN" | grep -q "Glue Local Signing"; then
    security unlock-keychain -p glue "$KEYCHAIN"
    scripts/sign-app.sh "$APP" "Glue Local Signing" "$KEYCHAIN"
  else
    scripts/sign-app.sh "$APP" -
    echo "Signed ad hoc: Accessibility and Screen Recording grants will not survive the next rebuild (run scripts/signing.sh once)" >&2
  fi
fi
# Leave unrelated commands alone; refresh links from an older glue bundle.
BIN_DIR="${GLUE_BIN_DIR:-$HOME/.local/bin}"
mkdir -p "$BIN_DIR"
LINK="$BIN_DIR/glue"
if [ -L "$LINK" ]; then
  case "$(readlink "$LINK")" in
    */glue.app/Contents/MacOS/glue) ln -sf "$PWD/$APP/Contents/MacOS/glue" "$LINK" ;;
    *) echo "Keeping existing $LINK" >&2 ;;
  esac
elif [ ! -e "$LINK" ]; then
  ln -s "$PWD/$APP/Contents/MacOS/glue" "$LINK"
else
  echo "Keeping existing $LINK" >&2
fi
echo "$APP"
