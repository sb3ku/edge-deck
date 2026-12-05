#!/bin/bash
# Builds dist/Edge Deck.app: the Swift app (mac/) with the Node.js service
# copied into Contents/Resources/app. Needs Xcode's command line tools and
# Node.js 20+ (the app runs the service on the installed Node.js).
#   mac/build.sh            build
#   mac/build.sh --install  build, then copy to /Applications and open it
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
APP="$ROOT/dist/Edge Deck.app"
VERSION="$(node -p "require('./package.json').version")"

swift build -c release --package-path mac
npm ci --omit=dev --no-audit --no-fund >/dev/null

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/app"
cp "mac/.build/release/EdgeDeck" "$APP/Contents/MacOS/Edge Deck"
sed "s/__VERSION__/$VERSION/g" mac/Info.plist > "$APP/Contents/Info.plist"
# Only what the service serves and runs; no Windows installer or tests.
cp main.cjs package.json LICENSE "$APP/Contents/Resources/app/"
cp -R lib src node_modules "$APP/Contents/Resources/app/"
mkdir -p "$APP/Contents/Resources/app/scripts" && cp scripts/claude-permission-hook.cjs "$APP/Contents/Resources/app/scripts/"

# App icon from the 256 px PNG.
ICONSET="$(mktemp -d)/EdgeDeck.iconset"; mkdir -p "$ICONSET"
for size in 16 32 128 256; do
  sips -z $size $size src/assets/app/edge-deck-256.png --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
  [ $size -le 128 ] && sips -z $((size * 2)) $((size * 2)) src/assets/app/edge-deck-256.png --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

# Sign with an Apple Development certificate when there is one: a stable
# identity keeps Keychain access across rebuilds. Ad-hoc otherwise.
IDENTITY="$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development|Developer ID Application/ {print $2; exit}')"
codesign --force --deep --sign "${IDENTITY:--}" "$APP"
echo "Built $APP ($VERSION)"

if [ "${1:-}" = "--install" ]; then
  pkill -x 'Edge Deck' || true
  sleep 1
  rm -rf "/Applications/Edge Deck.app"
  cp -R "$APP" /Applications/
  open "/Applications/Edge Deck.app"
  echo "Installed to /Applications"
fi
