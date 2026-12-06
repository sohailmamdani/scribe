import AVFoundation
import Speech
import UIKit

/// WebKit owns capture; Apple's speech service owns the on-device model. No
/// AVAudioSession or large Core ML model is opened in the keyboard process.
@MainActor
final class DirectKeyboardDictation {
    let capture = WebAudioCapture()
    var onState: ((DictationPhase, String) -> Void)?
    var onLevel: ((Double) -> Void)?
    var onTranscript: ((String) -> Void)?

    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var deadline: Task<Void, Never>?
    private var generation: UUID?
    private var finishing = false
    private var latestText = ""

    static var needsPermission: Bool {
        AVAudioApplication.shared.recordPermission != .granted
            || SFSpeechRecognizer.authorizationStatus() != .authorized
    }

    init() {
        capture.onStarted = { [weak self] in
            guard let self, self.generation != nil, !self.finishing else { return }
            self.deadline?.cancel()
            self.onState?(.recording, "Listening")
            // Apple's recognizer has a bounded utterance duration. Finish before
            // the service limit rather than losing a long recording to an error.
            self.setDeadline(seconds: 55) { $0.finish() }
        }
        capture.onAudio = { [weak self] data, rms in self?.append(data, rms: rms) }
        capture.onEnded = { [weak self] reason in
            guard let self, self.generation != nil else { return }
            if self.finishing, reason == "stopped" {
                self.request?.endAudio()
            } else {
                self.fail("Microphone interrupted. Try again or use Whisper in Scribe.")
            }
        }
    }

    func start(language: String) {
        cancel()
        guard !Self.needsPermission else {
            onState?(.failed, "Enable microphone and speech access in Scribe first.")
            return
        }
        guard capture.isReady, capture.canCapture(), !capture.isCapturing else {
            onState?(.failed, "Keyboard microphone is getting ready. Tap Retry.")
            return
        }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: language)),
              recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else {
            onState?(.failed, "On-device speech is unavailable for this language. Use Whisper in Scribe.")
            return
        }
        let token = UUID()
        generation = token
        finishing = false
        latestText = ""
        self.recognizer = recognizer
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.taskHint = .dictation
        self.request = request
        onState?(.preparing, "Starting keyboard microphone…")
        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            // Pass values across the callback boundary, not Speech objects.
            let text = result?.bestTranscription.formattedString
            let final = result?.isFinal == true
            let failed = error != nil
            Task { @MainActor [weak self] in
                guard let self, self.generation == token else { return }
                if let text { self.latestText = text }
                if final {
                    self.complete()
                } else if failed {
                    self.fail("On-device speech stopped before finishing. Tap Retry or use Whisper.")
                }
            }
        }
        setDeadline(seconds: 15) { $0.fail("Keyboard microphone did not start. Tap Retry or use Whisper.") }
        capture.start()
    }

    func finish() {
        guard generation != nil, !finishing else { return }
        finishing = true
        onState?(.transcribing, "Finishing on-device dictation…")
        // stop() waits for the JS acknowledgement before endAudio, preserving
        // all audio chunks already queued across the WebKit bridge.
        capture.stop()
        setDeadline(seconds: 15) { $0.fail("Speech recognition timed out. Tap Retry or use Whisper.") }
    }

    func cancel() {
        generation = nil
        deadline?.cancel()
        deadline = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        request = nil
        recognizer = nil
        capture.stop()
        finishing = false
        latestText = ""
        onLevel?(0)
    }

    private func append(_ data: Data, rms: Float) {
        guard generation != nil, !data.isEmpty, data.count.isMultiple(of: 2),
              let format = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                         sampleRate: WebAudioCapture.sampleRate,
                                         channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(data.count / 2)),
              let samples = buffer.int16ChannelData?[0] else { return }
        buffer.frameLength = buffer.frameCapacity
        data.copyBytes(to: UnsafeMutableRawBufferPointer(start: samples, count: data.count))
        request?.append(buffer)
        let decibels = 20 * log10(max(Double(rms), 0.000_001))
        onLevel?(max(0, min(1, (decibels + 55) / 55)))
    }

    private func complete() {
        let text = TranscriptPolisher.polish(latestText)
        cancel()
        guard !text.isEmpty else {
            onState?(.failed, "No speech detected. Tap Retry.")
            return
        }
        onTranscript?(text)
    }

    private func fail(_ message: String) {
        cancel()
        onState?(.failed, message)
    }

    private func setDeadline(seconds: Int, action: @escaping @MainActor (DirectKeyboardDictation) -> Void) {
        deadline?.cancel()
        let token = generation
        deadline = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self, self.generation == token else { return }
            action(self)
        }
    }
}
