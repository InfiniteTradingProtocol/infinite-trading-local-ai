// The Agent window's bridge, live: loads the real site hidden and sends model
// calls through it. Needs Ollama running (default model llama3.2:1b).
// xcrun swiftc -swift-version 5 $(ls mac/Sources/*.swift | grep -v App.swift) tests/agent-bridge/main.swift -o build/agent-bridge-test && build/agent-bridge-test
import AppKit
import WebKit

var failures = 0
func check(_ ok: Bool, _ what: String) { print(ok ? "  ok  " : "  FAIL", what); if !ok { failures += 1 } }

check(AgentBridge.isSite(scheme: "https", host: "www.infinitetrading.io"), "our site is allowed")
check(!AgentBridge.isSite(scheme: "http", host: "www.infinitetrading.io"), "not over http")
check(!AgentBridge.isSite(scheme: "https", host: "www.infinitetrading.io.evil.com"), "not a lookalike host")
check(AgentBridge.allowed(path: "api/chat", method: "POST"), "chat is allowed")
for (p, m) in [("api/delete", "DELETE"), ("api/pull", "POST"), ("api/create", "POST"), ("api/chat", "DELETE")] {
    check(!AgentBridge.allowed(path: p, method: m), "\(m) \(p) is refused")
}

check(AgentBridge.claudeAllowed(path: "v1/messages", method: "POST", query: ""), "Claude messages are allowed")
check(AgentBridge.claudeAllowed(path: "v1/models", method: "GET", query: "?limit=20"), "listing Claude models is allowed")
for (p, m, q) in [("v1/files", "POST", ""), ("v1/messages/batches", "POST", ""), ("v1/models", "DELETE", ""),
                  ("v1/models", "GET", "?x=1#y"), ("v1/models", "GET", "?a=%0d%0a"), ("v1/organizations/api_keys", "GET", "")] {
    check(!AgentBridge.claudeAllowed(path: p, method: m, query: q), "Claude \(m) \(p)\(q) is refused")
}
check(AgentBridge.headerValue("server-side-fallback-2026-07-01,compact-2026-01-12") != nil, "beta names pass")
check(AgentBridge.headerValue("x\r\nx-api-key: other") == nil, "a header can't smuggle another header")

let service = "Infinite Agent Manager Test \(UUID().uuidString)"
let first = try! AppKeychain.masterKey(service: service)
check(first.count == 32, "creates a 32-byte key")
check(try! AppKeychain.masterKey(service: service) == first, "the same key comes back")
try! AppKeychain.saveClaudeKey("sk-ant-api03-test-0000000000wxyz", service: service)
check(AppKeychain.claudeKeyHint(service: service) == "••••wxyz", "the Claude key hint is readable without the key")
check(AppKeychain.claudeKey(service: service) == "sk-ant-api03-test-0000000000wxyz", "the Claude key comes back")
AppKeychain.deleteClaudeKey(service: service)
check(AppKeychain.claudeKeyHint(service: service) == nil, "removing the Claude key removes it")
check(try! AppKeychain.masterKey(service: service) == first, "removing the Claude key keeps the master key")
AppKeychain.delete(service: service)

let model = ProcessInfo.processInfo.environment["ILA_TEST_MODEL"] ?? "llama3.2:1b"
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)

@MainActor func js(_ body: String) async -> String {
    await withCheckedContinuation { (done: CheckedContinuation<String, Never>) in
        AgentWindow.shared.web!.callAsyncJavaScript(body, arguments: [:], in: nil, in: .page) { r in
            switch r {
            case .success(let v): done.resume(returning: "\(v)")
            case .failure(let e): done.resume(returning: "ERROR \(e.localizedDescription)")
            }
        }
    }
}
func wait(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

Task { @MainActor in
    AgentWindow.shared.prepare(defaultModel: model)
    await wait(15)
    check(await js("return window.__ila?.defaultModel") == model, "the page received the default model")

    let tags = await js("const r = await fetch('http://localhost:11434/api/tags'); const j = await r.json(); return r.status + ' ' + j.models.length")
    check(tags.hasPrefix("200 "), "lists models from an https page (\(tags))")
    check(await js("return (await fetch('http://localhost:11434/api/pull', {method:'POST', body:'{}'}).catch(e => ({status:'refused'}))).status") == "refused", "the page can't download models")

    let chat = """
    const r = await fetch('http://127.0.0.1:11434/api/chat', {method:'POST', body: JSON.stringify({model:'\(model)', stream:true, messages:[{role:'user',content:'Say hi'}], options:{num_predict:12}})});
    const rd = r.body.getReader(); const d = new TextDecoder(); let n = 0, t = '';
    for (;;) { const {value, done} = await rd.read(); if (done) break; t += d.decode(value); n++; }
    const frames = t.trim().split('\\n').map(JSON.parse);
    return n + ' ' + frames.length + ' ' + frames.at(-1).done;
    """
    let streamed = await js(chat)
    let parts = streamed.split(separator: " ")
    check(parts.count == 3 && Int(parts[0])! > 1 && parts[2] == "true", "chat streams in pieces and finishes (\(streamed))")

    let abort = """
    const c = new AbortController();
    const p = fetch('http://127.0.0.1:11434/api/chat', {method:'POST', signal:c.signal, body: JSON.stringify({model:'\(model)', stream:true, messages:[{role:'user',content:'Count to 500'}]})});
    setTimeout(() => c.abort(), 50);
    try { const r = await p; const rd = r.body.getReader(); for (;;) { const {done} = await rd.read(); if (done) return 'finished'; } } catch (e) { return 'stopped'; }
    """
    check(await js(abort) == "stopped", "Stop cancels the request")

    let key = await js("return atob(await window.__ila.masterKey()).length")
    check(key == "32", "the page gets a 32-byte key from the Keychain (\(key))")
    // Only the master key: a Claude key the user saved in the app stays.
    AppKeychain.delete(service: AppKeychain.name, account: "Saved API keys")

    // Claude through the app, only when a key is saved in it (Harnesses tab). Costs a few tokens.
    if AppKeychain.claudeKeyHint() != nil {
        check(await js("return window.__ila.claude") == "1", "the page knows a Claude key is saved")
        let h = "{'x-api-key':'\(AgentBridge.claudePlaceholder)','anthropic-version':'2023-06-01','content-type':'application/json'}"
        let models = await js("const r = await fetch('https://api.anthropic.com/v1/models?limit=5', {headers:\(h)}); const j = await r.json(); return r.status + ' ' + j.data.length")
        check(models.hasPrefix("200 "), "lists Claude models with the saved key (\(models))")
        let sse = """
        const r = await fetch('https://api.anthropic.com/v1/messages', {method:'POST', headers:\(h), body: JSON.stringify({model:'claude-haiku-5-5', max_tokens:200, stream:true, messages:[{role:'user',content:'Say hi'}]})});
        const t = await r.text();
        return r.status + ' ' + r.headers.get('content-type').split(';')[0] + ' ' + t.includes('\\n\\n') + ' ' + t.includes('message_stop');
        """
        let streamed = await js(sse)
        check(streamed == "200 text/event-stream true true", "Claude streams events with their blank lines (\(streamed))")
        let raw = await js("const r = await fetch('https://api.anthropic.com/v1/models', {headers:{'x-api-key':'sk-ant-api03-wrong','anthropic-version':'2023-06-01','anthropic-dangerous-direct-browser-access':'true'}}); return r.status")
        check(raw == "401", "a real key in the page goes straight to Anthropic, not through the app (\(raw))")
    } else {
        print("  skip  Claude checks: no Claude key saved in the app")
    }

    await wait(4)
    let page = await js("return document.body.innerText.slice(0, 2000)")
    check(page.contains("Infinite Agent") && page.contains("Connect Wallet"), "the page shows the agent and the wallet button")
    check(!page.contains("Connect a model"), "the local model connected by itself")
    if let path = ProcessInfo.processInfo.environment["ILA_SHOT"],
       let img = try? await AgentWindow.shared.web!.takeSnapshot(configuration: nil),
       let t = img.tiffRepresentation, let p = NSBitmapImageRep(data: t)?.representation(using: .png, properties: [:]) {
        try? p.write(to: URL(fileURLWithPath: path))
    }
    print(failures == 0 ? "All passed" : "\(failures) failed")
    exit(failures == 0 ? 0 : 1)
}
app.run()
