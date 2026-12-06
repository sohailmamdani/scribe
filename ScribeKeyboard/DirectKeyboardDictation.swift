import AVFoundation
import UIKit

/// WebKit captures audio without foregrounding Scribe. The selected provider is
/// saved with each recording so retry never silently uploads local-only audio.
@MainActor
final class DirectKeyboardDictation {
    let capture = WebAudioCapture()
    private let engine = KeyboardWhisperEngine()
    private let online = OnlineTranscriptionClient()
    private var retryID: UUID?
    var onState: ((DictationPhase, String) -> Void)?
    var onLevel: ((Double) -> Void)?
    var onTranscript: ((String, String?) -> Void)?
    private weak var hostView: UIView?
    private var deadline: Task<Void, Never>?
    private var inference: Task<Void, Never>?
    private var generation: UUID?
    private var file: FileHandle?
    private var recording: Recording?
    private var bytesWritten = 0
    private var finishing = false

    private struct Recording: Codable {
        let id: UUID
        let language: String
        let documentID: String?
        var provider: KeyboardTranscriptionProvider?
        var effectiveProvider: KeyboardTranscriptionProvider { provider ?? .localWhisper }
    }
    private var metadataURL: URL? { KeyboardWhisperModel.directory?.appendingPathComponent("recording.json") }
    private func audioURL(_ id: UUID) -> URL? {
        KeyboardWhisperModel.directory?.appendingPathComponent("recording-\(id.uuidString).pcm")
    }
    private var savedRecording: Recording? {
        guard let metadataURL, let data = try? Data(contentsOf: metadataURL),
              let saved = try? JSONDecoder().decode(Recording.self, from: data),
              let url = audioURL(saved.id),
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 0, size <= 16_000 * 2 * 61 else { return nil }
        return saved
    }
    var hasSavedRecording: Bool { savedRecording != nil }
    static var needsSetup: Bool {
        AVAudioApplication.shared.recordPermission != .granted ||
            (SharedKeyboardPreferencesStore().preferences.transcriptionProvider == .openAI
             ? OnlineDictationCredentialStore.credential == nil : !KeyboardWhisperModel.isInstalled)
    }
    private var progress: String { (recording?.effectiveProvider ?? .localWhisper).progress }


    init() {
        capture.onStarted = { [weak self] in
            guard let self, self.generation != nil, !self.finishing else { return }
            self.onState?(.recording, "Listening")
            self.setDeadline(seconds: 60) { $0.finish() }
        }
        capture.onAudio = { [weak self] data, rms in self?.append(data, rms: rms) }
        capture.onEnded = { [weak self] reason in
            guard let self, self.generation != nil else { return }
            try? self.file?.close(); self.file = nil
            if self.finishing, reason == "stopped" { self.transcribeSavedRecording() }
            else { self.fail("Microphone interrupted. Tap Retry to transcribe the saved audio.") }
        }
    }

    func attach(to view: UIView) {
        hostView = view
        if SharedKeyboardPreferencesStore().preferences.recordInKeyboard { capture.attach(to: view) }
        engine.attach(to: view)
    }

    func start(language: String, documentID: String?, retry: Bool, providerOverride: KeyboardTranscriptionProvider? = nil) {
        suspend()
        generation = UUID()
        retryID = retry ? UUID() : nil
        if retry, var saved = savedRecording {
            if let providerOverride {
                saved.provider = providerOverride
                do {
                    guard let metadataURL else { throw OnlineTranscriptionClient.Failure(code: "storage_unavailable") }
                    try JSONEncoder().encode(saved).write(to: metadataURL, options: .atomic)
                } catch { fail("Could not update the saved recording."); return }
            }
            recording = saved
            transcribeSavedRecording()
            return
        }
        let provider = SharedKeyboardPreferencesStore().preferences.transcriptionProvider
        guard provider == .openAI ? OnlineDictationCredentialStore.credential != nil : KeyboardWhisperModel.isInstalled else {
            fail("Set up dictation in Scribe’s Keyboard Settings.")
            return
        }
        if let hostView { capture.attach(to: hostView) }
        guard capture.canCapture(), !capture.isCapturing else {
            fail("Keyboard microphone is getting ready. Tap Retry.")
            return
        }
        guard AVAudioApplication.shared.recordPermission == .granted else {
            fail("Allow microphone access in Scribe’s Keyboard Settings.")
            return
        }
        guard capture.isReady else {
            fail("Keyboard microphone is getting ready. Tap Retry.")
            return
        }
        discardSavedRecording()
        let languageCode = Locale(identifier: language).language.languageCode?.identifier ?? "auto"
        let newRecording = Recording(id: UUID(), language: languageCode, documentID: documentID, provider: provider)
        guard let url = audioURL(newRecording.id), let metadataURL else {
            fail("Scribe’s shared storage is unavailable. Enable Full Access and try again.")
            return
        }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
            file = try FileHandle(forWritingTo: url)
            try JSONEncoder().encode(newRecording).write(to: metadataURL, options: .atomic)
            recording = newRecording
            bytesWritten = 0
            finishing = false
            onState?(.preparing, "Starting keyboard microphone…")
            setDeadline(seconds: 20) { $0.fail("Keyboard microphone did not start. Tap Retry.") }
            capture.start()
        } catch { fail("Could not save the recording. Free some storage and try again.") }
    }

    func finish() {
        guard generation != nil, !finishing else { return }
        finishing = true
        onState?(.transcribing, progress)
        setDeadline(seconds: 180) { $0.fail("Transcription timed out. Your recording is saved; tap Retry.") }
        capture.stop() // The acknowledgement follows all queued audio messages.
    }

    /// Hiding the keyboard stops capture and inference, but preserves audio so
    /// changing apps or an interrupted inference does not lose a dictation.
    func suspend() {
        generation = nil
        deadline?.cancel(); deadline = nil
        inference?.cancel(); inference = nil
        engine.cancel()
        capture.stop()
        try? file?.close(); file = nil
        finishing = false
        onLevel?(0)
    }

    func cancel() {
        suspend()
        discardSavedRecording()
        recording = nil
    }

    private func append(_ data: Data, rms: Float) {
        guard generation != nil, file != nil, data.count.isMultiple(of: 2) else { return }
        let remaining = 16_000 * 2 * 60 - bytesWritten
        guard remaining > 0 else { finish(); return }
        do {
            let bounded = data.prefix(remaining)
            try file?.write(contentsOf: bounded)
            bytesWritten += bounded.count
        } catch { fail("The recording could not be saved. Check available storage."); return }
        let decibels = 20 * log10(max(Double(rms), 0.000_001))
        onLevel?(max(0, min(1, (decibels + 55) / 55)))
        if bytesWritten >= 16_000 * 2 * 60 { finish() }
    }

    private func transcribeSavedRecording() {
        guard let token = generation, let saved = savedRecording, let url = audioURL(saved.id) else {
            fail("No audio was recorded. Tap Dictate to try again.")
            return
        }
        recording = saved
        finishing = true
        onState?(.transcribing, progress)
        setDeadline(seconds: 180) { $0.fail("Transcription timed out. Your recording is saved; tap Retry.") }
        inference = Task { [weak self] in
            guard let self else { return }
            do {
                let raw: String
                if saved.effectiveProvider == .openAI {
                    guard let credential = OnlineDictationCredentialStore.credential else {
                        throw OnlineTranscriptionClient.Failure(code: "unauthorized")
                    }
                    raw = try await self.online.transcribe(pcm: Data(contentsOf: url), recordingID: saved.id,
                                                          language: saved.language, credential: credential, retryID: self.retryID)
                } else {
                    guard KeyboardWhisperModel.isInstalled else {
                        self.fail("Install Whisper Base in Keyboard Settings to transcribe this saved recording locally.")
                        return
                    }
                    raw = try await self.engine.transcribe(audioURL: url, language: saved.language)
                }
                guard self.generation == token else { return }
                let text = TranscriptPolisher.polish(raw)
                guard !text.isEmpty else {
                    self.cancel()
                    self.onState?(.failed, "No speech detected. Tap Dictate to try again.")
                    return
                }
                self.suspend()
                self.discardSavedRecording(id: saved.id)
                self.onTranscript?(text, saved.documentID)
            } catch {
                guard self.generation == token else { return }
                if let failure = error as? OnlineTranscriptionClient.Failure {
                    self.fail(failure.localizedDescription)
                } else {
                    self.fail("Transcription did not finish. Your recording is saved; tap Retry.")
                }
            }
        }
    }

    private func discardSavedRecording(id: UUID? = nil) {
        guard let metadataURL, let data = try? Data(contentsOf: metadataURL),
              let saved = try? JSONDecoder().decode(Recording.self, from: data),
              id == nil || id == saved.id else { return }
        if let url = audioURL(saved.id) { try? FileManager.default.removeItem(at: url) }
        try? FileManager.default.removeItem(at: metadataURL)
    }

    private func fail(_ message: String) {
        suspend()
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
