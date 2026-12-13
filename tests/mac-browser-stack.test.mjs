import test from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

import {
  createMacEphemeralDir,
  findMacNodeBinary,
  generateMacExitKillSwitchPf,
  macBrowserDataDir,
  renderMacBrowserInfoPlist,
  restrictMacDirMode,
  restrictMacFileMode,
} from "../mac/macos-browser.mjs";
import { createDinsBrowserApp } from "../src/browser-server.mjs";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, "..");

function httpGetJson(url) {
  return new Promise((resolve, reject) => {
    http
      .get(url, (res) => {
        const chunks = [];
        res.on("data", (c) => chunks.push(c));
        res.on("end", () => resolve({ status: res.statusCode, body: JSON.parse(Buffer.concat(chunks).toString("utf8")) }));
      })
      .on("error", reject);
  });
}

test("mac/macos-browser.mjs: Application Support paths, 0600/0700 perms, BSD pf kill-switch & Info.plist ATS", () => {
  const dataDir = macBrowserDataDir({
    platform: "darwin",
    homeDir: "/Users/alice",
    env: {},
  });
  assert.equal(dataDir, "/Users/alice/Library/Application Support/FlyingTomatoBrowser");

  const eph = createMacEphemeralDir("ft-mac-test-eph-");
  try {
    assert.equal(fs.existsSync(eph), true);
    assert.equal(restrictMacDirMode(eph), true);
    const f = path.join(eph, "secret.json");
    fs.writeFileSync(f, '{"ok":true}');
    assert.equal(restrictMacFileMode(f), true);
    assert.equal(fs.statSync(f).mode & 0o777, 0o600);
  } finally {
    fs.rmSync(eph, { recursive: true, force: true });
  }

  assert.equal(typeof findMacNodeBinary({}), "string");

  const pf = generateMacExitKillSwitchPf({
    vpnInterface: "utun4",
    browserPort: 8790,
    i2pSamPort: 7656,
    fullNodePort: 8787,
  });
  assert.ok(pf.includes("set block-policy drop"));
  assert.ok(pf.includes("pass quick on lo0 proto tcp from 127.0.0.1 to 127.0.0.1 port { 8790, 7656, 8787 }"));
  assert.ok(pf.includes("block drop in quick proto tcp from any to any port 8790"));
  assert.ok(pf.includes("pass out quick on utun4 all keep state"));
  assert.ok(pf.includes("block drop out quick on ! lo0"));

  assert.throws(() => generateMacExitKillSwitchPf({ vpnInterface: "utun4; rm -rf /" }), /Invalid macOS network interface/);
  assert.throws(() => generateMacExitKillSwitchPf({ browserPort: 22 }), /Invalid browserPort/);

  const plist = renderMacBrowserInfoPlist({ version: "0.01" });
  assert.ok(plist.includes("<key>CFBundleShortVersionString</key><string>0.01</string>"));
  assert.ok(plist.includes("<key>CFBundleIconFile</key><string>AppIcon</string>"));
  assert.ok(plist.includes("<key>NSAllowsArbitraryLoads</key><false/>"));
  assert.ok(plist.includes("<key>NSAllowsLocalNetworking</key><true/>"));
});

test("Native macOS Swift WKWebView + Keychain shell, .app builder, installer --dry-run & 1024px Rebel Mascot icon", () => {
  const swift = fs.readFileSync(path.join(ROOT, "mac", "FlyingTomatoBrowser.swift"), "utf8");
  assert.ok(swift.includes("WKWebsiteDataStore.nonPersistent()"), "WKWebView must use non-persistent zero-disk store");
  assert.ok(swift.includes('url.host == "127.0.0.1"'), "WKNavigationDelegate must restrict navigation strictly to 127.0.0.1");
  assert.ok(swift.includes("decisionHandler(.deny)"), "WKWebView must deny host hardware capture prompts");
  assert.ok(swift.includes("kSecAttrAccessibleWhenUnlockedThisDeviceOnly"), "Keychain bridge must pin device-only unlocked access");
  assert.ok(swift.includes("__FT_BROWSER_SESSION__"), "WKWebView shell must inject session descriptor at document start");

  const buildSh = fs.readFileSync(path.join(ROOT, "mac", "build-mac-browser-app.sh"), "utf8");
  assert.ok(buildSh.includes("iconutil -c icns"));
  assert.ok(buildSh.includes("app-icon.png"));
  assert.ok(buildSh.includes("codesign --force --deep --sign -"));

  const dryOut = execFileSync("bash", [path.join(ROOT, "mac", "install-mac-browser.sh"), "--dry-run"], { encoding: "utf8" });
  assert.ok(dryOut.includes("[DRY-RUN] Verified macOS browser install plan"));

  const binSh = fs.readFileSync(path.join(ROOT, "bin", "ft-browser-mac"), "utf8");
  assert.ok(binSh.includes("Flying Tomato Browser.app"));
  assert.ok(binSh.includes("--headless-crawler"));

  assert.ok(fs.statSync(path.join(ROOT, "mac", "app-icon.png")).size > 50_000, "1024x1024 mac/app-icon.png must exist");
  assert.equal(fs.existsSync(path.join(ROOT, "debian")), false, "Purely native macOS build must not ship Debian packaging");
  assert.equal(fs.existsSync(path.join(ROOT, "win")), false, "Purely native macOS build must not ship Windows packaging");
});

test("macOS browser-server.mjs: /api/health, 0600 browser-session.json lifecycle, /favicon.png & mac.killSwitchPf IPC", async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "ft-mac-srv-"));
  const app = createDinsBrowserApp({ port: 0, dataDir: tmpDir, initialMode: "destructive" });
  try {
    const info = await app.start();
    assert.ok(info.sessionFilePath && fs.existsSync(info.sessionFilePath), "start() must emit 0600 browser-session.json");
    assert.equal(fs.statSync(info.sessionFilePath).mode & 0o777, 0o600);
    const sess = JSON.parse(fs.readFileSync(info.sessionFilePath, "utf8"));
    assert.equal(sess.port, info.port);
    assert.equal(sess.sessionToken, info.sessionToken);
    assert.equal(sess.serverXPub, info.serverXPubHex);

    const health = await httpGetJson(`${info.url}/api/health`);
    assert.equal(health.status, 200);
    assert.equal(health.body.ok, true);
    assert.equal(health.body.platform, "macos");

    // Verify omnibox mascot favicon `/favicon.png` is served with image/png
    const favStatus = await new Promise((resolve, reject) => {
      http
        .get(`${info.url}/favicon.png`, (res) => {
          res.resume();
          resolve({ status: res.statusCode, ct: res.headers["content-type"] });
        })
        .on("error", reject);
    });
    assert.equal(favStatus.status, 200);
    assert.equal(favStatus.ct, "image/png");

    const st = await app.dispatchAction("status");
    assert.equal(st.platform, "macos");

    const pf = await app.dispatchAction("mac.killSwitchPf", { vpnInterface: "utun7" });
    assert.equal(pf.ok, true);
    assert.ok(pf.rules.includes("pass out quick on utun7"));

    const sf = info.sessionFilePath;
    await app.stop();
    assert.equal(fs.existsSync(sf), false, "stop() must unlink browser-session.json cleanly");
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});
