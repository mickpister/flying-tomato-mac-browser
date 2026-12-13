#!/usr/bin/env bash
# Flying Tomato macOS Browser (v0.01) — Native macOS Installer (Apple Silicon & Intel)
# Flags:
#   --destructive         (Default: RAM-only amnesic sessions, zero disk history)
#   --persistent          (Android-compatible 24-word ceremony + PQ certs + 0600 vault.ftb)
#   --headless-crawler    (CLI ZK-Gopher .tomato crawler install only)
#   --build-app           (Compile native WKWebView `Flying Tomato Browser.app` with AppIcon.icns)
#   --apply-pf-killswitch (Generate BSD pf fail-closed kill-switch anchor)
#   --vpn-interface=utun4 (VPN utun interface for pf kill-switch)
#   --dry-run             (Print install plan without modifying host)
set -euo pipefail

MAC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$MAC_DIR/.." && pwd)"
MODE="destructive"
HEADLESS=0
BUILD_APP=0
APPLY_PF=0
DRY_RUN=0
VPN_IFACE="utun4"
PORT="${TOMATO_BROWSER_PORT:-8790}"
INSTALL_DIR="${TOMATO_BROWSER_INSTALL_DIR:-$HOME/Applications/FlyingTomatoBrowser}"
DATA_DIR="${TOMATO_BROWSER_DATA_DIR:-$HOME/Library/Application Support/FlyingTomatoBrowser}"

for arg in "$@"; do
  case "$arg" in
    --destructive) MODE="destructive" ;;
    --persistent) MODE="persistent" ;;
    --headless-crawler) HEADLESS=1 ;;
    --build-app) BUILD_APP=1 ;;
    --apply-pf-killswitch) APPLY_PF=1 ;;
    --vpn-interface=*) VPN_IFACE="${arg#*=}" ;;
    --port=*) PORT="${arg#*=}" ;;
    --dry-run) DRY_RUN=1 ;;
  esac
done

echo "=== Flying Tomato macOS Browser v0.01 Installer ==="
echo "  Mode:        $MODE"
echo "  InstallDir:  $INSTALL_DIR"
echo "  DataDir:     $DATA_DIR"
echo "  Loopback:    http://127.0.0.1:$PORT"
echo "  Headless:    $HEADLESS"
echo "  Build .app:  $BUILD_APP"

if [ "$DRY_RUN" = "1" ]; then
  echo "[DRY-RUN] Verified macOS browser install plan (no host changes made)."
  exit 0
fi

command -v node >/dev/null 2>&1 || { echo "Node.js >= 22.6.0 required. Install via: brew install node@22" >&2; exit 1; }

mkdir -p "$INSTALL_DIR" "$DATA_DIR" "$HOME/.local/bin"
chmod 700 "$DATA_DIR"

for d in core src ui mac bin whitepaper; do
  rm -rf "$INSTALL_DIR/$d"
  cp -R "$REPO_ROOT/$d" "$INSTALL_DIR/$d"
done
cp "$REPO_ROOT/package.json" "$INSTALL_DIR/package.json"
[ -f "$REPO_ROOT/package-lock.json" ] && cp "$REPO_ROOT/package-lock.json" "$INSTALL_DIR/package-lock.json"

(cd "$INSTALL_DIR" && (npm ci --omit=dev 2>/dev/null || npm install --omit=dev))
chmod +x "$INSTALL_DIR/bin/ft-browser-mac" "$INSTALL_DIR/mac/build-mac-browser-app.sh" "$INSTALL_DIR/mac/install-mac-browser.sh"
ln -sf "$INSTALL_DIR/bin/ft-browser-mac" "$HOME/.local/bin/ft-browser-mac"

if [ "$BUILD_APP" = "1" ] && [ "$HEADLESS" = "0" ]; then
  "$INSTALL_DIR/mac/build-mac-browser-app.sh" "$HOME/Applications"
fi

if [ "$APPLY_PF" = "1" ]; then
  PF_FILE="$DATA_DIR/com.flyingtomato.browser.pf.conf"
  (cd "$INSTALL_DIR" && node -e 'import("./mac/macos-browser.mjs").then(m => process.stdout.write(m.generateMacExitKillSwitchPf({ vpnInterface: process.argv[1], browserPort: Number(process.argv[2]) })))' "$VPN_IFACE" "$PORT") > "$PF_FILE"
  chmod 600 "$PF_FILE"
  echo "Generated BSD pf fail-closed kill-switch anchor: $PF_FILE"
fi

echo "Installation complete! Launch via: ft-browser-mac --$MODE"
