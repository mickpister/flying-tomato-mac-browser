// Native macOS Hardened WKWebView + Keychain Shell for Flying Tomato macOS Browser (v0.01).
// Compiled on macOS by `mac/build-mac-browser-app.sh` with Cocoa, WebKit, and Security frameworks.
//
// Security boundaries:
//  - Auto-launches `node src/browser-server.mjs` bound strictly to `127.0.0.1:<port>` (Apple Silicon & Intel Homebrew aware).
//  - Non-persistent `WKWebsiteDataStore.nonPersistent()` (zero WebKit disk cache, history, or cookies).
//  - Strict `WKNavigationDelegate` canceling ALL external clearnet/file/javascript URLs (`http://127.0.0.1:<port>` ONLY).
//  - Denies all host hardware capture prompts (`WKPermissionDecision.deny`) and external popups.
//  - Reads 0600 `browser-session.json` natively and injects `window.__FT_BROWSER_SESSION__` at document start.
//  - Bridges native macOS Keychain Services (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`) for optional Persistent Mode unlock.
//  - Cleanly terminates the child Node server and wipes Destructive-mode session state on quit.
import Cocoa
import Security
import WebKit

final class BrowserAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    private var window: NSWindow?
    private var webView: WKWebView?
    private var nodeProcess: Process?
    private let keychainService = "com.flyingtomato.browser.vault"

    private var browserPort: Int {
        if let raw = ProcessInfo.processInfo.environment["TOMATO_BROWSER_PORT"], let p = Int(raw), p > 0 {
            return p
        }
        return 8790
    }

    private var sessionMode: String {
        if CommandLine.arguments.contains("--persistent") { return "persistent" }
        let envMode = (ProcessInfo.processInfo.environment["TOMATO_BROWSER_MODE"] ?? "destructive").lowercased()
        return envMode == "persistent" ? "persistent" : "destructive"
    }

    private var dataDir: String {
        if let envDir = ProcessInfo.processInfo.environment["TOMATO_BROWSER_DATA_DIR"], !envDir.isEmpty {
            return envDir
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/FlyingTomatoBrowser")
            .path
    }

    private func resolveAppRoot() -> String {
        if let envRoot = ProcessInfo.processInfo.environment["TOMATO_BROWSER_ROOT"], !envRoot.isEmpty {
            return envRoot
        }
        if let resPath = Bundle.main.resourcePath {
            let bundled = (resPath as NSString).appendingPathComponent("app")
            if FileManager.default.fileExists(atPath: (bundled as NSString).appendingPathComponent("src/browser-server.mjs")) {
                return bundled
            }
        }
        var cur = URL(fileURLWithPath: Bundle.main.bundlePath)
        for _ in 0..<6 {
            cur.deleteLastPathComponent()
            let cand = cur.appendingPathComponent("src/browser-server.mjs").path
            if FileManager.default.fileExists(atPath: cand) {
                return cur.path
            }
        }
        return FileManager.default.currentDirectoryPath
    }

    private func findNodeBinary() -> String {
        let cands = [
            ProcessInfo.processInfo.environment["TOMATO_NODE_BIN"],
            "/opt/homebrew/opt/node@22/bin/node",
            "/opt/homebrew/bin/node",
            "/usr/local/opt/node@22/bin/node",
            "/usr/local/bin/node",
            "/usr/bin/node"
        ].compactMap { $0 }
        for c in cands where FileManager.default.isExecutableFile(atPath: c) {
            return c
        }
        return "/usr/bin/env"
    }

    private func isLoopbackHealthy(port: Int) -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/api/health") else { return false }
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        var req = URLRequest(url: url)
        req.timeoutInterval = 0.6
        URLSession.shared.dataTask(with: req) { _, resp, _ in
            if let http = resp as? HTTPURLResponse, http.statusCode == 200 { ok = true }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 0.8)
        return ok
    }

    private func startBackendIfNeeded() {
        if isLoopbackHealthy(port: browserPort) { return }
        let root = resolveAppRoot()
        let script = (root as NSString).appendingPathComponent("src/browser-server.mjs")
        guard FileManager.default.fileExists(atPath: script) else { return }

        let nodeBin = findNodeBinary()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: nodeBin)
        proc.arguments = nodeBin.hasSuffix("/env")
            ? ["node", script, "--\(sessionMode)"]
            : [script, "--\(sessionMode)"]
        proc.currentDirectoryURL = URL(fileURLWithPath: root)

        var env = ProcessInfo.processInfo.environment
        env["TOMATO_BROWSER_PORT"] = String(browserPort)
        env["TOMATO_BROWSER_MODE"] = sessionMode
        env["TOMATO_BROWSER_DATA_DIR"] = dataDir
        env["TOMATO_BROWSER_PLATFORM"] = "macos"
        proc.environment = env

        do {
            try proc.run()
            nodeProcess = proc
            for _ in 0..<50 {
                if isLoopbackHealthy(port: browserPort) { break }
                Thread.sleep(forTimeInterval: 0.15)
            }
        } catch {
            NSLog("Failed to launch Flying Tomato macOS Browser backend: \(error)")
        }
    }

    private func loadSessionDescriptor() -> (port: Int, token: String, serverXPub: String)? {
        let candidates = [
            (dataDir as NSString).appendingPathComponent("browser-session.json"),
            (NSTemporaryDirectory() as NSString).appendingPathComponent("ft-mac-browser-session-\(browserPort).json")
        ]
        for file in candidates {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: file)),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let token = obj["sessionToken"] as? String,
                  let pub = obj["serverXPub"] as? String else {
                continue
            }
            let p = (obj["port"] as? Int) ?? browserPort
            return (p, token, pub)
        }
        return nil
    }

    private func buildSessionScript() -> WKUserScript? {
        guard let session = loadSessionDescriptor() else { return nil }
        let payload: [String: Any] = [
            "sessionToken": session.token,
            "serverXPub": session.serverXPub,
            "mode": sessionMode,
            "nativeMacWKWebView": true
        ]
        guard let json = try? JSONSerialization.data(withJSONObject: payload),
              let jsonStr = String(data: json, encoding: .utf8) else {
            return nil
        }
        let js = "Object.defineProperty(window, '__FT_BROWSER_SESSION__', { value: Object.freeze(\(jsonStr)), writable: false, configurable: false });"
        return WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupAppMenu()
        startBackendIfNeeded()
        openBrowserWindow()
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let proc = nodeProcess, proc.isRunning {
            proc.terminate()
            proc.waitUntilExit()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }

    private func setupAppMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: "Reload Browser Session", action: #selector(reloadBrowser), keyEquivalent: "r"))
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(NSMenuItem(title: "Quit Flying Tomato Browser", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = appMenu
        NSApp.mainMenu = mainMenu
    }

    @objc private func reloadBrowser() {
        webView?.reload()
    }

    private func openBrowserWindow() {
        let rect = NSRect(x: 0, y: 0, width: 1320, height: 860)
        let win = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.minSize = NSSize(width: 980, height: 660)
        win.center()
        let label = sessionMode == "persistent" ? "Persistent" : "Destructive (RAM-Only)"
        win.title = "Flying Tomato macOS Browser v0.01 — \(label)"
        win.delegate = self

        let controller = WKUserContentController()
        controller.add(self, name: "ftBrowserMac")
        if let script = buildSessionScript() {
            controller.addUserScript(script)
        }

        let config = WKWebViewConfiguration()
        config.userContentController = controller
        config.websiteDataStore = WKWebsiteDataStore.nonPersistent()

        let wv = WKWebView(frame: rect, configuration: config)
        wv.navigationDelegate = self
        wv.uiDelegate = self

        let targetPort = loadSessionDescriptor()?.port ?? browserPort
        if let url = URL(string: "http://127.0.0.1:\(targetPort)/") {
            wv.load(URLRequest(url: url))
        }
        win.contentView = wv
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window = win
        webView = wv
    }

    // Strict loopback-only navigation guard: WKWebView can NEVER touch clearnet or file:// directly
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        let expectedPort = loadSessionDescriptor()?.port ?? browserPort
        if url.scheme == "http", url.host == "127.0.0.1", (url.port ?? 80) == expectedPort {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
    }

    // Block all external popups & new windows
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        return nil
    }

    // Deny all host hardware capture prompts inside the browser shell
    @available(macOS 12.0, *)
    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        decisionHandler(.deny)
    }

    // Native macOS Keychain Services bridge (`ftBrowserMac`) for optional Persistent Mode phrase storage
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "ftBrowserMac", let dict = message.body as? [String: Any], let op = dict["op"] as? String else {
            return
        }
        let reqId = dict["id"] as? String ?? ""
        if op == "keychain.save", let secret = dict["secret"] as? String {
            let ok = keychainWrite(account: "browser-vault", secret: secret)
            replyNative(reqId: reqId, result: ["ok": ok])
        } else if op == "keychain.load" {
            let val = keychainRead(account: "browser-vault")
            replyNative(reqId: reqId, result: ["ok": val != nil, "secret": val ?? ""])
        } else if op == "keychain.delete" {
            keychainDelete(account: "browser-vault")
            replyNative(reqId: reqId, result: ["ok": true])
        }
    }

    private func replyNative(reqId: String, result: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: ["id": reqId, "result": result]),
              let str = String(data: data, encoding: .utf8) else { return }
        DispatchQueue.main.async {
            self.webView?.evaluateJavaScript("window.__FT_MAC_REPLY__ && window.__FT_MAC_REPLY__(\(str));", completionHandler: nil)
        }
    }

    private func keychainWrite(account: String, secret: String) -> Bool {
        keychainDelete(account: account)
        guard let data = secret.data(using: .utf8) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecValueData as String: data
        ]
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    private func keychainRead(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func keychainDelete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

let app = NSApplication.shared
let delegate = BrowserAppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
