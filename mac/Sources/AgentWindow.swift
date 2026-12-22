import AppKit
import WebKit

// The Infinite Agent in its own window. The page comes from the website; this
// file adds one thing it can't do from there: an https page may not call the
// Ollama on this Mac, so its model requests are carried over by the app.

/// The key that encrypts API keys saved in the Agent window. Held in one
/// Keychain item named after this app; after an update macOS asks to allow it.
enum AppKeychain {
    static let name = "Infinite Agent Manager"

    static func masterKey(service: String = name) throws -> Data {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "Saved API keys",
        ]
        var found: CFTypeRef?
        var read = query
        read[kSecReturnData as String] = true
        let status = SecItemCopyMatching(read as CFDictionary, &found)
        if status == errSecSuccess, let data = found as? Data { return data }
        // Only a missing item is created: a refused read must never replace saved keys.
        guard status == errSecItemNotFound else { throw Ollama.Failure("Keychain access wasn't allowed.") }
        var key = Data(count: 32)
        guard key.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }) == errSecSuccess else {
            throw Ollama.Failure("Couldn't create a key.")
        }
        query[kSecValueData as String] = key
        query[kSecAttrLabel as String] = service
        query[kSecAttrDescription as String] = "Encrypts API keys saved in the Infinite Agent window"
        guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else { throw Ollama.Failure("Couldn't save to the Keychain.") }
        return key
    }

    static func delete(service: String, account: String? = nil) {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        if let account { query[kSecAttrAccount as String] = account }
        SecItemDelete(query as CFDictionary)
    }

    // MARK: Claude Console API key
    // Its own item, read only by this app when it forwards the Agent window's
    // Claude requests: the page never receives the key.

    static let claudeAccount = "Claude API key"

    private static func claudeQuery(_ service: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: claudeAccount]
    }

    /// Reads the key; macOS may ask to allow it after an update, so call it off the main thread.
    static func claudeKey(service: String = name) -> String? {
        var read = claudeQuery(service)
        read[kSecReturnData as String] = true
        var found: CFTypeRef?
        guard SecItemCopyMatching(read as CFDictionary, &found) == errSecSuccess, let data = found as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// The last four characters shown in the app, read without the key itself.
    static func claudeKeyHint(service: String = name) -> String? {
        var read = claudeQuery(service)
        read[kSecReturnAttributes as String] = true
        var found: CFTypeRef?
        guard SecItemCopyMatching(read as CFDictionary, &found) == errSecSuccess,
              let attrs = found as? [String: Any] else { return nil }
        return attrs[kSecAttrComment as String] as? String ?? "Saved"
    }

    static func saveClaudeKey(_ key: String, service: String = name) throws {
        SecItemDelete(claudeQuery(service) as CFDictionary)
        var add = claudeQuery(service)
        add[kSecValueData as String] = Data(key.utf8)
        add[kSecAttrLabel as String] = "\(service): Claude API key"
        add[kSecAttrComment as String] = "••••" + key.suffix(4)
        add[kSecAttrDescription as String] = "Claude Console API key used by the Infinite Agent window"
        guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { throw Ollama.Failure("Couldn't save to the Keychain.") }
    }

    static func deleteClaudeKey(service: String = name) {
        SecItemDelete(claudeQuery(service) as CFDictionary)
    }
}

/// Checks and saves the Claude key the Agent window uses.
enum ClaudeKey {
    static func check(_ raw: String) async throws -> String {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.hasPrefix("sk-ant-oat") {
            throw Ollama.Failure("Claude subscription tokens only work in Claude's own apps. Use a Console API key (sk-ant-api…).")
        }
        guard key.hasPrefix("sk-ant-"), key.count > 20, !key.contains(where: { $0.isWhitespace }) else {
            throw Ollama.Failure("Paste a Claude Console API key. It starts with sk-ant-api.")
        }
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/models?limit=1")!, timeoutInterval: 20)
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue(AgentBridge.anthropicVersion, forHTTPHeaderField: "anthropic-version")
        let status: Int
        do { status = ((try await URLSession.shared.data(for: request)).1 as? HTTPURLResponse)?.statusCode ?? 0 }
        catch { throw Ollama.Failure("Couldn't reach Anthropic. Check your connection.") }
        switch status {
        case 200: return key
        case 401, 403: throw Ollama.Failure("Anthropic rejected this key.")
        default: throw Ollama.Failure("Anthropic answered \(status). Try again in a moment.")
        }
    }
}

enum AgentBridge {
    static let home = URL(string: "https://www.infinitetrading.io/agent-app")!
    private static let hosts: Set<String> = ["www.infinitetrading.io", "infinitetrading.io"]
    /// The only Ollama calls the page can make: reading models and chatting.
    private static let routes = ["api/tags": "GET", "api/version": "GET", "api/show": "POST", "api/chat": "POST"]

    static func isSite(scheme: String?, host: String?) -> Bool {
        scheme == "https" && hosts.contains(host ?? "")
    }

    static func allowed(path: String, method: String) -> Bool { routes[path] == method }

    // Claude: the page sends this placeholder as its key and the app puts the
    // saved key in its place. Only messages and the model list are carried.
    static let claudePlaceholder = "ila-keychain"
    static let anthropicVersion = "2023-06-01"
    private static let claudeRoutes = ["v1/messages": "POST", "v1/models": "GET"]

    static func claudeAllowed(path: String, method: String, query: String) -> Bool {
        claudeRoutes[path] == method && query.range(of: #"^(\?[A-Za-z0-9_=&.-]{1,200})?$"#, options: .regularExpression) != nil
    }

    /// anthropic-version / anthropic-beta values: names, dates and commas only.
    static func headerValue(_ v: Any?) -> String? {
        guard let s = v as? String, !s.isEmpty,
              s.range(of: #"^[A-Za-z0-9,_.-]{1,300}$"#, options: .regularExpression) != nil else { return nil }
        return s
    }

    /// Runs before the page's own scripts. Replaces fetch for Ollama addresses,
    /// and for Claude requests that carry the placeholder key.
    static func script(defaultModel: String?, claude: Bool = false) -> String {
        let settings = (try? JSONSerialization.data(withJSONObject: ["defaultModel": defaultModel ?? "", "claude": claude]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return """
        (() => {
          if (!["https://www.infinitetrading.io", "https://infinitetrading.io"].includes(location.origin)) return;
          const local = /^http:\\/\\/(?:localhost|127\\.0\\.0\\.1)(?::\\d+)?\\/(api\\/[a-z]+)$/;
          const claude = /^https:\\/\\/api\\.anthropic\\.com\\/(v1\\/[a-z]+)(\\?[^#]*)?$/;
          const post = (m) => window.webkit.messageHandlers.ilaBridge.postMessage(m);
          const open = new Map();
          const keys = new Map();
          let next = 0;
          const page = window.fetch.bind(window);
          window.__ila = Object.assign(\(settings), {
            head(id, v) {
              const c = open.get(id);
              const status = typeof v === "number" ? v : v.status;
              const type = (typeof v === "number" ? "" : v.type) || "application/x-ndjson";
              if (c) c.resolve(new Response(c.body, { status, headers: { "Content-Type": type } }));
            },
            push(id, text) { open.get(id)?.stream.enqueue(new TextEncoder().encode(text)); },
            masterKey() {
              const id = ++next;
              return new Promise((resolve, reject) => {
                keys.set(id, { resolve, reject });
                post({ id, masterKey: true });
              });
            },
            key(id, value) {
              const k = keys.get(id);
              if (!k) return;
              keys.delete(id);
              if (value) k.resolve(value);
              else k.reject(new Error("Allow Infinite Agent Manager in the Keychain prompt to use your saved keys."));
            },
            end(id, error) {
              const c = open.get(id);
              if (!c) return;
              open.delete(id);
              if (error) { c.reject(new TypeError(error)); try { c.stream.error(new TypeError(error)); } catch {} }
              else { try { c.stream.close(); } catch {} }
            },
          });
          const carry = (init, message) => {
            const id = ++next;
            return new Promise((resolve, reject) => {
              const cancel = () => post({ id, cancel: true });
              let stream;
              const body = new ReadableStream({ start(c) { stream = c; }, cancel });
              open.set(id, { resolve, reject, body, stream });
              init.signal?.addEventListener("abort", () => {
                cancel();
                window.__ila.end(id, "Aborted");
              });
              post(Object.assign({ id, method: init.method ?? "GET", body: typeof init.body === "string" ? init.body : "" }, message));
            });
          };
          window.fetch = (input, init = {}) => {
            const url = typeof input === "string" ? input : input.url ?? String(input);
            const m = local.exec(url);
            if (m) return carry(init, { path: m[1] });
            const c = claude.exec(url);
            if (c && typeof input === "string") {
              const h = new Headers(init.headers);
              if (h.get("x-api-key") === "\(claudePlaceholder)")
                return carry(init, { claude: c[1], query: c[2] ?? "",
                  version: h.get("anthropic-version") ?? "", beta: h.get("anthropic-beta") ?? "" });
            }
            return page(input, init);
          };
        })();
        """
    }
}

@MainActor
final class AgentWindow: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    static let shared = AgentWindow()

    private(set) var web: WKWebView?
    private var window: NSWindow?
    private var requests: [Int: Task<Void, Never>] = [:]

    func show(defaultModel: String?) {
        prepare(defaultModel: defaultModel)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    private var defaultModel: String?

    private func bridgeScript() -> WKUserScript {
        WKUserScript(source: AgentBridge.script(defaultModel: defaultModel, claude: AppKeychain.claudeKeyHint() != nil),
                     injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }

    /// After the Claude key is saved or removed, an open window picks it up.
    func settingsChanged() {
        guard let web else { return }
        web.configuration.userContentController.removeAllUserScripts()
        web.configuration.userContentController.addUserScript(bridgeScript())
        web.reload()
    }

    func prepare(defaultModel: String?) {
        guard web == nil else { return }
        self.defaultModel = defaultModel
        let config = WKWebViewConfiguration()
        config.userContentController.addUserScript(bridgeScript())
        config.userContentController.add(self, name: "ilaBridge")
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 1180, height: 800), configuration: config)
        view.navigationDelegate = self
        view.uiDelegate = self
        let w = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                         backing: .buffered, defer: false)
        w.title = "Infinite Agent"
        w.isReleasedWhenClosed = false
        w.contentView = view
        w.minSize = NSSize(width: 760, height: 560)
        w.center()
        w.setFrameAutosaveName("InfiniteAgentWindow")
        web = view
        window = w
        view.load(URLRequest(url: AgentBridge.home))
    }

    // MARK: Model requests from the page

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        let origin = message.frameInfo.securityOrigin
        guard message.frameInfo.isMainFrame, AgentBridge.isSite(scheme: origin.`protocol`, host: origin.host),
              let m = message.body as? [String: Any], let id = m["id"] as? Int else { return }
        if m["cancel"] != nil {
            requests.removeValue(forKey: id)?.cancel()
            return
        }
        if m["masterKey"] != nil {
            // Off the main thread: this waits for the user if macOS shows a prompt.
            Task.detached { [weak self] in
                let key = try? AppKeychain.masterKey()
                await self?.call("key", id, key?.base64EncodedString())
            }
            return
        }
        let method = m["method"] as? String ?? ""
        if let route = m["claude"] as? String {
            claude(id: id, route: route, method: method, message: m)
            return
        }
        let path = m["path"] as? String ?? ""
        guard AgentBridge.allowed(path: path, method: method) else {
            reply("end", id, "This request isn't allowed.")
            return
        }
        var request = URLRequest(url: Ollama.base.appendingPathComponent(path), timeoutInterval: 900)
        request.httpMethod = method
        if let body = m["body"] as? String, !body.isEmpty {
            request.httpBody = Data(body.utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        requests[id] = Task { [weak self] in
            do {
                let (bytes, response) = try await URLSession.shared.bytes(for: request)
                await self?.call("head", id, (response as? HTTPURLResponse)?.statusCode ?? 500)
                for try await line in bytes.lines { await self?.call("push", id, line + "\n") }
                self?.reply("end", id, nil)
            } catch {
                if !Task.isCancelled { self?.reply("end", id, "Couldn't reach Ollama.") }
            }
            self?.requests[id] = nil
        }
    }

    /// A Claude request from the page, sent with the key from the Keychain.
    private func claude(id: Int, route: String, method: String, message m: [String: Any]) {
        let query = m["query"] as? String ?? ""
        guard AgentBridge.claudeAllowed(path: route, method: method, query: query),
              let url = URL(string: "https://api.anthropic.com/\(route)\(query)") else {
            reply("end", id, "This request isn't allowed.")
            return
        }
        var request = URLRequest(url: url, timeoutInterval: 900)
        request.httpMethod = method
        request.setValue(AgentBridge.headerValue(m["version"]) ?? AgentBridge.anthropicVersion, forHTTPHeaderField: "anthropic-version")
        if let beta = AgentBridge.headerValue(m["beta"]) { request.setValue(beta, forHTTPHeaderField: "anthropic-beta") }
        if method == "POST", let body = m["body"] as? String, !body.isEmpty {
            request.httpBody = Data(body.utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let prepared = request
        requests[id] = Task { [weak self] in
            var request = prepared
            // Off the main thread: this waits for the user if macOS shows a prompt.
            guard let key = await Task.detached(operation: { AppKeychain.claudeKey() }).value else {
                self?.reply("end", id, "No Claude key is saved in Infinite Agent Manager.")
                self?.requests[id] = nil
                return
            }
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            do {
                let (bytes, response) = try await URLSession.shared.bytes(for: request)
                let http = response as? HTTPURLResponse
                await self?.call("head", id, ["status": http?.statusCode ?? 500,
                                              "type": http?.value(forHTTPHeaderField: "Content-Type") ?? "application/json"])
                // Byte by byte up to each newline: server-sent events need their blank lines,
                // which `lines` drops, and a character never splits across two pushes.
                var line = Data()
                for try await byte in bytes {
                    line.append(byte)
                    if byte == 0x0A {
                        await self?.call("push", id, String(decoding: line, as: UTF8.self))
                        line.removeAll(keepingCapacity: true)
                    }
                }
                if !line.isEmpty { await self?.call("push", id, String(decoding: line, as: UTF8.self)) }
                self?.reply("end", id, nil)
            } catch {
                if !Task.isCancelled { self?.reply("end", id, "Couldn't reach Claude.") }
            }
            self?.requests[id] = nil
        }
    }

    private func reply(_ fn: String, _ id: Int, _ value: Any?) { Task { await call(fn, id, value) } }

    /// Values travel as arguments, never spliced into the script text.
    private func call(_ fn: String, _ id: Int, _ value: Any?) async {
        guard let web else { return }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            web.callAsyncJavaScript("window.__ila?.\(fn)(id, value)", arguments: ["id": id, "value": value ?? NSNull()],
                                    in: nil, in: .page) { _ in done.resume() }
        }
    }

    // MARK: Staying on the site

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        let url = action.request.url
        guard action.targetFrame?.isMainFrame == true, !AgentBridge.isSite(scheme: url?.scheme, host: url?.host) else {
            decisionHandler(.allow)
            return
        }
        if let url { NSWorkspace.shared.open(url) }
        decisionHandler(.cancel)
    }

    /// New windows (wallet sites, docs) open in the default browser.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url { NSWorkspace.shared.open(url) }
        return nil
    }
}
