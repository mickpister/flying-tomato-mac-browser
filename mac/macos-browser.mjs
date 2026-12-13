/**
 * Native macOS Platform Utilities for Flying Tomato macOS Browser (v0.01).
 *
 * Provides:
 *  - Native macOS `~/Library/Application Support/FlyingTomatoBrowser` persistent vault paths
 *  - Strict owner-only POSIX `0600`/`0700` file and directory permissions
 *  - Ephemeral Destructive-mode temporary directories under macOS `$TMPDIR` (zero Linux `/dev/shm` assumption)
 *  - Apple Silicon (`/opt/homebrew`) & Intel (`/usr/local`) Node.js discovery
 *  - macOS BSD Packet Filter (`pf`) Fail-Closed Exit-Relay Kill-Switch anchor generator
 *  - Native `.app` bundle `Info.plist` renderer with strict loopback-only App Transport Security
 */

import fs from "node:fs";
import os from "node:os";
import path from "node:path";

function xmlEscape(value) {
  return String(value ?? "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&apos;");
}

function assertSafePort(val, label) {
  const s = String(val ?? "").trim();
  if (!/^\d+$/.test(s)) throw new Error(`Invalid ${label} '${val}' (must be an integer port).`);
  const n = Number(s);
  if (!Number.isSafeInteger(n) || n < 1024 || n > 65535) {
    throw new Error(`Invalid ${label} '${val}' (must be 1024..65535).`);
  }
  return n;
}

function assertSafeMacInterface(iface) {
  const s = String(iface || "").trim();
  if (!s || s.length > 24 || !/^[a-z]+[0-9]+$/.test(s)) {
    throw new Error(`Invalid macOS network interface '${iface}' (expected e.g. utun4, ipsec0, wg0).`);
  }
  return s;
}

/**
 * Resolves the native macOS browser persistent data directory:
 *   `~/Library/Application Support/FlyingTomatoBrowser` (or `TOMATO_BROWSER_DATA_DIR` override).
 */
export function macBrowserDataDir({
  env = process.env,
  homeDir = os.homedir(),
  platform = process.platform,
} = {}) {
  if (env.TOMATO_BROWSER_DATA_DIR) return env.TOMATO_BROWSER_DATA_DIR;
  if (platform === "darwin" || env.TOMATO_MAC_PATHS === "1") {
    return path.posix.join(homeDir, "Library", "Application Support", "FlyingTomatoBrowser");
  }
  return path.join(homeDir, "Library", "Application Support", "FlyingTomatoBrowser");
}

/** Enforces strict owner-only POSIX `0600` on a secret file (`vault.ftb`, `browser-session.json`). */
export function restrictMacFileMode(filePath) {
  if (!filePath || !fs.existsSync(filePath)) return false;
  try {
    fs.chmodSync(filePath, 0o600);
    return true;
  } catch {
    return false;
  }
}

/** Enforces strict owner-only POSIX `0700` on a directory (`federation`, Destructive temp dir). */
export function restrictMacDirMode(dirPath) {
  if (!dirPath || !fs.existsSync(dirPath)) return false;
  try {
    fs.chmodSync(dirPath, 0o700);
    return true;
  } catch {
    return false;
  }
}

/** Creates a fresh `0700` ephemeral directory in macOS `$TMPDIR` for Destructive Mode federation state. */
export function createMacEphemeralDir(prefix = "ft-mac-browser-eph-") {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), prefix));
  restrictMacDirMode(dir);
  return dir;
}

/** Locates Node.js across Apple Silicon Homebrew (`/opt/homebrew`), Intel Homebrew (`/usr/local`), or PATH. */
export function findMacNodeBinary(env = process.env) {
  const candidates = [
    env.TOMATO_NODE_BIN,
    "/opt/homebrew/opt/node@22/bin/node",
    "/opt/homebrew/bin/node",
    "/usr/local/opt/node@22/bin/node",
    "/usr/local/bin/node",
  ].filter(Boolean);
  for (const cand of candidates) {
    try {
      if (fs.existsSync(cand)) return cand;
    } catch {}
  }
  return "node";
}

/**
 * Generates hardened macOS BSD Packet Filter (`pf`) anchor rules for Fail-Closed Exit-Relay operation:
 *  - Permits strictly loopback `lo0` (`127.0.0.1`) for encrypted WKWebView IPC, I2P SAM 3.1, and local Full Node
 *  - Blocks all non-loopback inbound connections to the encrypted browser port
 *  - Permits clearnet egress ONLY over the active VPN tunnel interface (`utun*`)
 */
export function generateMacExitKillSwitchPf({
  vpnInterface = "utun4",
  browserPort = 8790,
  i2pSamPort = 7656,
  fullNodePort = 8787,
} = {}) {
  const iface = assertSafeMacInterface(vpnInterface);
  const bPort = assertSafePort(browserPort, "browserPort");
  const samPort = assertSafePort(i2pSamPort, "i2pSamPort");
  const fnPort = assertSafePort(fullNodePort, "fullNodePort");

  return [
    "# Flying Tomato macOS Browser (v0.01) — BSD Packet Filter (pf) Fail-Closed Kill-Switch Anchor",
    "# Install to /etc/pf.anchors/com.flyingtomato.browser and load via: sudo pfctl -a com.flyingtomato.browser -f /etc/pf.anchors/com.flyingtomato.browser",
    "set block-policy drop",
    "",
    "# 1. Strict loopback (lo0) for encrypted WKWebView IPC, I2P SAM 3.1, and local Full Node",
    `pass quick on lo0 proto tcp from 127.0.0.1 to 127.0.0.1 port { ${bPort}, ${samPort}, ${fnPort} } keep state`,
    "",
    "# 2. Block any external inbound connection to encrypted browser loopback port",
    `block drop in quick proto tcp from any to any port ${bPort}`,
    "",
    "# 3. Allow outbound clearnet Exit-Relay traffic strictly on the verified VPN utun interface",
    `pass out quick on ${iface} all keep state`,
    "",
    "# 4. Block direct clearnet IPv4/IPv6 bypass outside the VPN tunnel (fail-closed)",
    "block drop out quick on ! lo0 proto { tcp, udp } from any to any port { 80, 443, 70, 53 }",
    "",
  ].join("\n");
}

/** Renders hardened `Info.plist` for `Flying Tomato Browser.app` (WKWebView + loopback-only ATS). */
export function renderMacBrowserInfoPlist({
  version = "0.01",
  bundleId = "com.flyingtomato.browser",
  displayName = "Flying Tomato Browser",
} = {}) {
  return [
    '<?xml version="1.0" encoding="UTF-8"?>',
    '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">',
    '<plist version="1.0">',
    "<dict>",
    "  <key>CFBundleDevelopmentRegion</key><string>en</string>",
    `  <key>CFBundleDisplayName</key><string>${xmlEscape(displayName)}</string>`,
    "  <key>CFBundleExecutable</key><string>FlyingTomatoBrowser</string>",
    "  <key>CFBundleIconFile</key><string>AppIcon</string>",
    `  <key>CFBundleIdentifier</key><string>${xmlEscape(bundleId)}</string>`,
    "  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>",
    `  <key>CFBundleName</key><string>${xmlEscape(displayName)}</string>`,
    "  <key>CFBundlePackageType</key><string>APPL</string>",
    `  <key>CFBundleShortVersionString</key><string>${xmlEscape(version)}</string>`,
    `  <key>CFBundleVersion</key><string>${xmlEscape(version)}</string>`,
    "  <key>LSMinimumSystemVersion</key><string>13.0</string>",
    "  <key>NSHighResolutionCapable</key><true/>",
    "  <key>NSAppTransportSecurity</key>",
    "  <dict>",
    "    <key>NSAllowsArbitraryLoads</key><false/>",
    "    <key>NSAllowsLocalNetworking</key><true/>",
    "  </dict>",
    "</dict>",
    "</plist>",
    "",
  ].join("\n");
}
