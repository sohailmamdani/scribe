import Foundation
import CryptoKit

/// A separate GGML representation of Whisper Base for WebKit. WhisperKit's
/// Core ML models cannot be loaded by the WebAssembly engine.
enum KeyboardWhisperModel {
    nonisolated static let byteCount = 59_707_625
    nonisolated static let sha256 = "422f1ae452ade6f30a004d7e5c6a43195e4433bc370bf23fac9cc591f01a8898"
    nonisolated static let downloadURL = URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-base-q5_1.bin")!

    #if os(iOS)
    static var directory: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: SharedDictationStore.appGroupIdentifier)?
            .appendingPathComponent("KeyboardWhisper", isDirectory: true)
    }
    static var modelURL: URL? { directory?.appendingPathComponent("base-q5_1.bin") }
    static var isInstalled: Bool {
        guard let modelURL,
              let size = try? modelURL.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return false }
        return size == byteCount
    }
    #endif

    nonisolated static func validate(_ url: URL) throws -> Bool {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        var size = 0
        while let chunk = try file.read(upToCount: 262_144), !chunk.isEmpty {
            size += chunk.count
            guard size <= byteCount else { return false }
            hash.update(data: chunk)
        }
        return size == byteCount && hash.finalize().map { String(format: "%02x", $0) }.joined() == sha256
    }
}
