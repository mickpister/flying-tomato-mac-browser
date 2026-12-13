#!/usr/bin/env bash
# Compiles the native macOS WKWebView application bundle `mac/dist/Flying Tomato Browser.app`
# with multi-resolution `AppIcon.icns` generated from `mac/app-icon.png` (Rebel Tomato emblem).
set -euo pipefail

MAC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$MAC_DIR/.." && pwd)"
OUT_DIR="${1:-$MAC_DIR/dist}"
APP_BUNDLE="$OUT_DIR/Flying Tomato Browser.app"
CONTENTS="$APP_BUNDLE/Contents"

if [ "$(uname -s)" != "Darwin" ]; then
  echo "mac/build-mac-browser-app.sh must be run on macOS with Xcode Command Line Tools (swiftc, sips, iconutil)." >&2
  exit 1
fi

command -v swiftc >/dev/null 2>&1 || { echo "Install Xcode CLT: xcode-select --install" >&2; exit 1; }

rm -rf "$APP_BUNDLE"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources/app"

# 1. Compile native Swift WKWebView + Keychain executable
swiftc -O \
  -framework Cocoa \
  -framework WebKit \
  -framework Security \
  "$MAC_DIR/FlyingTomatoBrowser.swift" \
  -o "$CONTENTS/MacOS/FlyingTomatoBrowser"

# 2. Generate Apple multi-resolution AppIcon.icns from 1024x1024 mac/app-icon.png
ICONSET="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET"
for sz in 16 32 128 256 512; do
  sips -z "$sz" "$sz" "$MAC_DIR/app-icon.png" --out "$ICONSET/icon_${sz}x${sz}.png" >/dev/null
  dbl=$((sz * 2))
  sips -z "$dbl" "$dbl" "$MAC_DIR/app-icon.png" --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$CONTENTS/Resources/AppIcon.icns"
rm -rf "$(dirname "$ICONSET")"

# 3. Render Info.plist via mac/macos-browser.mjs
node -e 'import("./mac/macos-browser.mjs").then(m => process.stdout.write(m.renderMacBrowserInfoPlist()))' \
  > "$CONTENTS/Info.plist"

# 4. Bundle browser runtime cleanly inside Contents/Resources/app
for d in core src ui mac bin whitepaper; do
  cp -R "$REPO_ROOT/$d" "$CONTENTS/Resources/app/$d"
done
cp "$REPO_ROOT/package.json" "$CONTENTS/Resources/app/package.json"
[ -f "$REPO_ROOT/package-lock.json" ] && cp "$REPO_ROOT/package-lock.json" "$CONTENTS/Resources/app/package-lock.json"
if [ -d "$REPO_ROOT/node_modules" ]; then
  cp -R "$REPO_ROOT/node_modules" "$CONTENTS/Resources/app/node_modules"
fi

# 5. Ad-hoc sign bundle for Apple Silicon / Gatekeeper local execution
codesign --force --deep --sign - "$APP_BUNDLE" >/dev/null 2>&1 || true

echo "Built native macOS browser app: $APP_BUNDLE"
