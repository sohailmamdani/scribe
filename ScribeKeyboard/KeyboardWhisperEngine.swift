import CryptoKit
import UIKit
import WebKit

/// Only small file chunks cross the native bridge. The model and all inference
/// allocations belong to WebKit's content process, not the keyboard extension.
@MainActor
final class KeyboardWhisperEngine: NSObject, WKNavigationDelegate {
    private weak var hostView: UIView?
    private var web: WKWebView?
    private var ready: CheckedContinuation<Void, Error>?
    private var initialNavigationPending = false

    func attach(to view: UIView) { hostView = view }

    func transcribe(audioURL: URL, language: String) async throws -> String {
        cancel()
        guard let hostView, hostView.window != nil,
              let modelURL = KeyboardWhisperModel.modelURL,
              KeyboardWhisperModel.isInstalled,
              let scriptURL = Bundle.main.url(forResource: "whisper", withExtension: "js"),
              let source = try? String(contentsOf: scriptURL, encoding: .utf8) else {
            throw Failure("Open Scribe’s Keyboard Settings to install direct dictation.")
        }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(WhisperReadyHandler(self), name: "whisperReady")
        let page = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
        page.navigationDelegate = self
        page.alpha = 0.01
        page.isUserInteractionEnabled = false
        page.accessibilityElementsHidden = true
        web = page
        hostView.addSubview(page)
        hostView.sendSubviewToBack(page)
        defer { if web === page { cancel() } }
        let html = """
        <!doctype html><meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline' 'wasm-unsafe-eval'; connect-src 'none'">
        <script>
        var Module = { print: () => {}, printErr: () => {},
          onRuntimeInitialized: () => window.webkit.messageHandlers.whisperReady.postMessage('ready'),
          onAbort: () => window.webkit.messageHandlers.whisperReady.postMessage('failed') };
        window.onerror = () => window.webkit.messageHandlers.whisperReady.postMessage('failed');
        </script><script>\(source)</script>
        """
        try await withCheckedThrowingContinuation { continuation in
            ready = continuation
            initialNavigationPending = true
            page.loadHTMLString(html, baseURL: URL(string: "https://keyboard-whisper.invalid/"))
        }
        try check(page)
        try await loadFile(modelURL, path: "/model.bin", page: page, verifyModel: true)
        guard try await page.evaluateJavaScript("Module.loadModel()") as? Bool == true else {
            throw Failure("Whisper could not load. Your recording is saved; tap Retry.")
        }
        _ = try await page.evaluateJavaScript("Module.FS.unlink('/model.bin')")
        try check(page)
        try await loadFile(audioURL, path: "/audio.pcm", page: page, verifyModel: false)
        let result = try await page.callAsyncJavaScript(
            "return Module.transcribe(language);", arguments: ["language": language], in: nil, contentWorld: .page
        )
        try check(page)
        guard let text = result as? String, !text.hasPrefix("ERROR:") else {
            throw Failure("Whisper stopped before finishing. Your recording is saved; tap Retry.")
        }
        return text
    }

    private func loadFile(_ url: URL, path: String, page: WKWebView, verifyModel: Bool) async throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        _ = try await page.callAsyncJavaScript(
            "globalThis.transferFile = Module.FS.open(path, 'w');", arguments: ["path": path], in: nil, contentWorld: .page
        )
        var hash = SHA256()
        var count = 0
        while let data = try file.read(upToCount: 262_144), !data.isEmpty {
            try check(page)
            count += data.count
            guard count <= (verifyModel ? KeyboardWhisperModel.byteCount : 16_000 * 2 * 61) else {
                throw Failure("The saved dictation files are invalid. Set up direct dictation again.")
            }
            if verifyModel { hash.update(data: data) }
            // Constant script text avoids retaining a different compiled script
            // for every model chunk in JavaScriptCore's source cache.
            _ = try await page.callAsyncJavaScript(
                "const bytes = Uint8Array.from(atob(chunk), c => c.charCodeAt(0)); Module.FS.write(transferFile, bytes, 0, bytes.length);",
                arguments: ["chunk": data.base64EncodedString()], in: nil, contentWorld: .page
            )
        }
        _ = try await page.evaluateJavaScript("Module.FS.close(transferFile)")
        if verifyModel {
            let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
            guard count == KeyboardWhisperModel.byteCount, digest == KeyboardWhisperModel.sha256 else {
                throw Failure("The direct dictation model is damaged. Reinstall it in Keyboard Settings.")
            }
        }
    }

    private func check(_ page: WKWebView) throws {
        try Task.checkCancellation()
        guard web === page, hostView?.window != nil else { throw CancellationError() }
    }

    func cancel() {
        ready?.resume(throwing: CancellationError())
        ready = nil
        web?.configuration.userContentController.removeScriptMessageHandler(forName: "whisperReady")
        web?.stopLoading()
        web?.loadHTMLString("", baseURL: nil)
        web?.removeFromSuperview()
        web = nil
    }

    fileprivate func handle(_ message: WKScriptMessage) {
        guard message.webView === web, let value = message.body as? String else { return }
        didReceive(value)
    }

    private func didReceive(_ value: String) {
        guard let ready else { return }
        self.ready = nil
        if value == "ready" { ready.resume() }
        else { ready.resume(throwing: Failure("Whisper could not start. Your recording is saved; tap Retry.")) }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { if webView === web { didReceive("failed") } }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { if webView === web { didReceive("failed") } }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let allowed = initialNavigationPending && action.targetFrame?.isMainFrame == true
            && action.navigationType == .other
            && action.request.url?.absoluteString == "https://keyboard-whisper.invalid/"
        initialNavigationPending = false
        decisionHandler(allowed ? .allow : .cancel)
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}

private final class WhisperReadyHandler: NSObject, WKScriptMessageHandler {
    weak var engine: KeyboardWhisperEngine?
    init(_ engine: KeyboardWhisperEngine) { self.engine = engine }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated { engine?.handle(message) }
    }
}
