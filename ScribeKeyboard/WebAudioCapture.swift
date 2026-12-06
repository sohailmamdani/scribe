// Adapted from Stephan Cilliers' ios-keyboard-dictation (MIT).
// See docs/licenses/ios-keyboard-dictation-MIT.txt.
import UIKit
import WebKit

/// Captures microphone audio from inside a keyboard extension by running `getUserMedia`
/// in a hidden `WKWebView`. WebKit performs the capture in its own processes, which avoids
/// the keyboard-process audio restrictions that break `AVAudioEngine` / `AudioQueue`.
///
/// Emits 16 kHz mono Int16 PCM chunks through `onAudio`.
@MainActor
final class WebAudioCapture: NSObject {
    static let sampleRate: Double = 16_000

    var onReady: (() -> Void)?
    var onStarted: (() -> Void)?
    var onAudio: ((Data, Float) -> Void)?
    var onEnded: ((String) -> Void)?
    var canCapture: () -> Bool = { false }

    private(set) var isReady = false
    private(set) var isCapturing = false
    private var webView: WKWebView?
    private var heartbeat: Timer?
    private var stopDeadline: Task<Void, Never>?
    private var generation: String?
    private var isStopping = false
    private var initialNavigationPending = false

    /// The web view must live in the keyboard's view hierarchy for WebKit to capture.
    func attach(to view: UIView) {
        guard webView == nil else { return }
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: configuration)
        self.webView = webView
        configuration.userContentController.add(WeakMessageHandler(self), name: "capture")
        webView.uiDelegate = self
        webView.navigationDelegate = self
        webView.alpha = 0.01
        webView.isUserInteractionEnabled = false
        webView.accessibilityElementsHidden = true
        view.addSubview(webView)
        view.sendSubviewToBack(webView)
        // https base URL gives the page a secure context, which getUserMedia requires.
        loadPage()
    }

    private func loadPage() {
        initialNavigationPending = true
        webView?.loadHTMLString(Self.page, baseURL: URL(string: "https://keyboard-dictation.invalid/"))
    }

    func start() {
        guard let webView, isReady, !isCapturing, canCapture() else { return }
        let token = UUID().uuidString
        generation = token
        isStopping = false
        isCapturing = true
        heartbeat = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.canCapture(), self.webView?.window != nil else {
                    self.stop()
                    return
                }
                _ = try? await self.webView?.evaluateJavaScript("captureHeartbeat()")
            }
        }
        webView.evaluateJavaScript("startCapture('\(token)'); 0") { [weak self] _, error in
            guard let self, self.generation == token else { return }
            if error != nil { self.finish(reason: "Could not start the keyboard microphone.") }
        }
    }

    func stop() {
        guard let webView, isCapturing, !isStopping else { return }
        isStopping = true
        heartbeat?.invalidate()
        heartbeat = nil
        let token = generation
        // The script posts 'stopped' after its last PCM message. Preserve that
        // ordering so the recognizer receives the tail before endAudio().
        webView.evaluateJavaScript("stopCapture(); 0") { [weak self] _, error in
            guard let self, self.generation == token else { return }
            if error != nil { self.finish(reason: "The keyboard microphone stopped responding.") }
        }
        stopDeadline = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard let self, self.isCapturing, self.generation == token else { return }
            // Stop WebKit capture even if the JS acknowledgement was lost.
            await self.webView?.setMicrophoneCaptureState(.none)
            guard self.generation == token else { return }
            self.finish(reason: "stopped")
        }
    }

    func tearDown() {
        stop()
        webView?.setMicrophoneCaptureState(.none, completionHandler: nil)
        webView?.stopLoading()
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "capture")
        webView?.removeFromSuperview()
        webView = nil
        isReady = false
    }

    private func finish(reason: String) {
        heartbeat?.invalidate()
        heartbeat = nil
        stopDeadline?.cancel()
        stopDeadline = nil
        guard isCapturing else { return }
        webView?.setMicrophoneCaptureState(.none, completionHandler: nil)
        isCapturing = false
        generation = nil
        isStopping = false
        onEnded?(reason)
    }

    fileprivate func handle(_ body: Any) {
        guard let message = body as? [String: Any], let type = message["type"] as? String else { return }
        guard type == "ready" || (isCapturing && message["token"] as? String == generation) else { return }
        switch type {
        case "ready":
            isReady = true
            onReady?()
        case "started":
            onStarted?()
        case "audio":
            guard isCapturing, let base64 = message["data"] as? String, let data = Data(base64Encoded: base64) else { return }
            onAudio?(data, (message["rms"] as? NSNumber)?.floatValue ?? 0)
        case "stopped":
            finish(reason: "stopped")
        case "interrupted", "failed":
            finish(reason: "\(type): \(message["reason"] as? String ?? "unknown")")
        default:
            break
        }
    }

    private static let page = """
    <!doctype html><html><head><meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; connect-src 'none'"></head><body><script>
    const targetRate = \(Int(sampleRate));
    const post = message => window.webkit.messageHandlers.capture.postMessage(message);
    const encode = samples => {
      const bytes = new Uint8Array(samples.buffer, 0, samples.length * 2);
      let binary = '';
      for (let i = 0; i < bytes.length; i += 0x8000) binary += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
      return btoa(binary);
    };
    let lastHeartbeat = performance.now();
    window.captureHeartbeat = () => { lastHeartbeat = performance.now(); };
    let stopCapture = () => {};
    window.stopCapture = () => stopCapture();
    window.addEventListener('pagehide', () => stopCapture());
    window.startCapture = async token => {
      stopCapture();
      const post = message => window.webkit.messageHandlers.capture.postMessage({ ...message, token });
      let stopping = false, stream, context, source, processor, sink, watchdog;
      const audioSession = navigator.audioSession;
      const previousType = audioSession?.type ?? 'auto';
      const cleanup = () => {
        if (stopping) return;
        stopping = true;
        clearInterval(watchdog);
        if (processor) { processor.onaudioprocess = null; processor.disconnect(); }
        source?.disconnect();
        sink?.disconnect();
        stream?.getTracks().forEach(track => track.stop());
        context?.close().catch(() => {});
        if (audioSession) audioSession.onstatechange = null;
        try { if (audioSession) audioSession.type = previousType; } catch (_) {}
      };
      const interrupted = reason => { if (!stopping) { cleanup(); post({ type: 'interrupted', reason }); } };
      stopCapture = () => { if (!stopping) { cleanup(); post({ type: 'stopped' }); } };
      lastHeartbeat = performance.now();
      watchdog = setInterval(() => { if (performance.now() - lastHeartbeat > 3000) interrupted('native-heartbeat-expired'); }, 500);
      try {
        try { if (audioSession) audioSession.type = 'play-and-record'; } catch (_) {}
        stream = await navigator.mediaDevices.getUserMedia({
          audio: { echoCancellation: true, noiseSuppression: true, autoGainControl: true },
        });
        if (stopping) { stream.getTracks().forEach(track => track.stop()); return; }
        const track = stream.getAudioTracks()[0];
        track.onended = () => interrupted('track-ended');
        // Defer the AudioContext until capture: creating one can take audio focus.
        context = new AudioContext({ latencyHint: 'interactive' });
        await context.resume();
        if (stopping) { context.close().catch(() => {}); return; }
        processor = context.createScriptProcessor(1024, 1, 1);
        sink = context.createGain();
        sink.gain.value = 0;
        processor.connect(sink);
        sink.connect(context.destination);
        source = context.createMediaStreamSource(stream);
        source.connect(processor);
        context.onstatechange = () => { if (context.state !== 'running') interrupted('context-' + context.state); };
        if (audioSession) audioSession.onstatechange = () => { if (audioSession.state === 'interrupted') interrupted('audio-session-interrupted'); };
        lastHeartbeat = performance.now();
        const step = context.sampleRate / targetRate;
        let position = 0, sum = 0, count = 0;
        processor.onaudioprocess = event => {
          const input = event.inputBuffer.getChannelData(0);
          const output = new Int16Array(Math.ceil(input.length / step) + 1);
          let written = 0, energy = 0;
          for (const sample of input) {
            energy += sample * sample; sum += sample; count += 1; position += 1;
            if (position >= step) {
              position -= step;
              output[written++] = Math.max(-1, Math.min(1, sum / count)) * 32767;
              sum = 0; count = 0;
            }
          }
          if (written > 0) post({ type: 'audio', data: encode(output.subarray(0, written)), rms: Math.sqrt(energy / input.length) });
        };
        post({ type: 'started', sampleRate: context.sampleRate });
      } catch (error) {
        if (stopping) return;
        cleanup();
        post({ type: 'failed', reason: error.name + ': ' + error.message });
      }
    };
    post({ type: 'ready' });
    </script></body></html>
    """
}

extension WebAudioCapture: WKUIDelegate, WKNavigationDelegate {
    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        decisionHandler(
            isCapturing && !isStopping && canCapture() && frame.isMainFrame
                && origin.protocol == "https" && origin.host == "keyboard-dictation.invalid"
                && type == .microphone ? .grant : .deny
        )
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        isReady = false
        finish(reason: "web content process terminated")
        loadPage()
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        // WebKit reports the supplied base URL for loadHTMLString on iOS.
        // Allow that one local-document load, then deny every navigation.
        let url = navigationAction.request.url?.absoluteString
        let allowed = initialNavigationPending && navigationAction.targetFrame?.isMainFrame == true
            && navigationAction.navigationType == .other
            && (url == "https://keyboard-dictation.invalid/" || url == "about:blank")
        initialNavigationPending = false
        decisionHandler(allowed ? .allow : .cancel)
    }
}

/// Breaks the retain cycle between `WKUserContentController` and its handler.
private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WebAudioCapture?
    init(_ target: WebAudioCapture) { self.target = target }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated { target?.handle(message.body) }
    }
}
