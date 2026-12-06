import AVFoundation
import SwiftUI

@MainActor
final class KeyboardWhisperSetup: ObservableObject {
    @Published private(set) var isInstalling = false
    @Published private(set) var message = ""
    @Published private(set) var installed = KeyboardWhisperModel.isInstalled

    func install() async -> Bool {
        guard !isInstalling else { return false }
        isInstalling = true
        defer { isInstalling = false }
        let granted = await AVAudioApplication.requestRecordPermission()
        guard granted else {
            message = "Allow microphone access in iOS Settings → Scribe."
            return false
        }
        guard let directory = KeyboardWhisperModel.directory, let destination = KeyboardWhisperModel.modelURL else {
            message = "Shared keyboard storage is unavailable. Reinstall Scribe and try again."
            return false
        }
        do {
            if installed, try await Task.detached(priority: .utility, operation: {
                try KeyboardWhisperModel.validate(destination)
            }).value {
                message = "Whisper Base is ready for direct dictation."
                return true
            }
            message = "Downloading Whisper Base (60 MB)…"
            var request = URLRequest(url: KeyboardWhisperModel.downloadURL)
            request.timeoutInterval = 300
            let (temporary, response) = try await URLSession.shared.download(for: request)
            defer { try? FileManager.default.removeItem(at: temporary) }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw SetupError.download
            }
            message = "Checking the model…"
            guard try await Task.detached(priority: .utility, operation: {
                try KeyboardWhisperModel.validate(temporary)
            }).value else { throw SetupError.invalidModel }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let staged = directory.appendingPathComponent(UUID().uuidString + ".partial")
            defer { try? FileManager.default.removeItem(at: staged) }
            try FileManager.default.copyItem(at: temporary, to: staged)
            if FileManager.default.fileExists(atPath: destination.path) {
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: staged)
            } else {
                try FileManager.default.moveItem(at: staged, to: destination)
            }
            var values = URLResourceValues(); values.isExcludedFromBackup = true
            var modelURL = destination; try modelURL.setResourceValues(values)
            installed = true
            message = "Whisper Base is ready for direct dictation."
            return true
        } catch {
            message = "Model setup did not finish. Tap to retry. " + error.localizedDescription
            installed = KeyboardWhisperModel.isInstalled
            return false
        }
    }

    private enum SetupError: LocalizedError {
        case download, invalidModel
        var errorDescription: String? {
            switch self {
            case .download: "The model server did not return a download."
            case .invalidModel: "The downloaded model failed its integrity check."
            }
        }
    }
}
