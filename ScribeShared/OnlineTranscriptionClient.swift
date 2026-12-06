import Foundation

/// Wire protocol shared by setup and the keyboard. The OpenAI key is only on the gateway.
nonisolated struct OnlineTranscriptionClient: Sendable {
    nonisolated static let baseURL = URL(string: "https://re.tail31901a.ts.net/scribe/v1")!
    // Separate private listener: the old public compatibility route cannot enroll devices.
    nonisolated static let registrationURL = URL(string: "https://re.tail31901a.ts.net:8443/scribe/v1/register")!
    nonisolated static let maximumBytes = 16_000 * 2 * 60
    let session: URLSession

    nonisolated init(session: URLSession? = nil) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 35
        configuration.timeoutIntervalForResource = 180
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        self.session = session ?? URLSession(configuration: configuration, delegate: NoTranscriptionRedirects(), delegateQueue: nil)
    }

    nonisolated struct Credential: Codable, Equatable, Sendable {
        let token: String
        let deviceID: String
        enum CodingKeys: String, CodingKey { case token; case deviceID = "device_id" }
    }
    nonisolated private struct Reply: Decodable { let status: String?; let text: String?; let error: String? }

    nonisolated static func makeRegistrationToken() -> String {
        (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
    }

    nonisolated func register(token: String) async throws -> Credential {
        guard token.count == 64, token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw Failure(code: "invalid_registration")
        }
        var request = URLRequest(url: Self.registrationURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["token": token])
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw decodeFailure(data) }
        let credential = try JSONDecoder().decode(Credential.self, from: data)
        guard credential.token == token, credential.deviceID.count == 16,
              credential.deviceID.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw Failure(code: "invalid_response")
        }
        return credential
    }

    nonisolated func pair(code: String) async throws -> Credential {
        guard code.count == 64, code.allSatisfy(\.isHexDigit) else { throw Failure(code: "invalid_invitation") }
        var request = URLRequest(url: Self.baseURL.appendingPathComponent("pair"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["code": code])
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw decodeFailure(data) }
        let credential = try JSONDecoder().decode(Credential.self, from: data)
        guard credential.token.count == 64, credential.token.allSatisfy(\.isHexDigit), credential.deviceID.count == 16 else {
            throw Failure(code: "invalid_response")
        }
        return credential
    }

    nonisolated func disconnect(_ credential: Credential) async throws {
        var request = URLRequest(url: Self.baseURL.appendingPathComponent("device"))
        request.httpMethod = "DELETE"
        request.setValue("Bearer " + credential.token, forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode
        guard status == 204 || status == 401 else { throw decodeFailure(data) }
    }

    nonisolated func transcribe(pcm: Data, recordingID: UUID, language: String, credential: Credential,
                               retryID: UUID? = nil) async throws -> String {
        guard pcm.count >= 3_200, pcm.count <= Self.maximumBytes, pcm.count.isMultiple(of: 2) else {
            throw Failure(code: "invalid_audio")
        }
        let endpoint = Self.baseURL.appendingPathComponent("transcriptions")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer " + credential.token, forHTTPHeaderField: "Authorization")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue(recordingID.uuidString.lowercased(), forHTTPHeaderField: "X-Recording-ID")
        if language != "auto" { request.setValue(language, forHTTPHeaderField: "X-Language") }
        if let retryID { request.setValue(retryID.uuidString.lowercased(), forHTTPHeaderField: "X-Retry-ID") }
        request.httpBody = pcm
        var (data, response) = try await session.data(for: request)
        // Polling is read-only; no automatic resubmission or additional paid attempts.
        for _ in 0..<120 {
            try Task.checkCancellation()
            let status = (response as? HTTPURLResponse)?.statusCode
            if status == 200 {
                guard let text = try JSONDecoder().decode(Reply.self, from: data).text else {
                    throw Failure(code: "invalid_response")
                }
                return text
            }
            guard status == 202 else { throw decodeFailure(data) }
            try await Task.sleep(for: .seconds(1))
            request = URLRequest(url: endpoint.appendingPathComponent(recordingID.uuidString.lowercased()))
            request.setValue("Bearer " + credential.token, forHTTPHeaderField: "Authorization")
            (data, response) = try await session.data(for: request)
        }
        throw Failure(code: "timeout")
    }

    nonisolated private func decodeFailure(_ data: Data) -> Failure {
        Failure(code: (try? JSONDecoder().decode(Reply.self, from: data).error) ?? "service_unavailable")
    }

    nonisolated struct Failure: LocalizedError, Sendable {
        let code: String
        nonisolated var errorDescription: String? {
            switch code {
            case "unauthorized": "Reconnect online dictation in Scribe’s Keyboard Settings."
            case "registration_denied": "Connect Tailscale using your Scribe server’s account, then retry."
            case "registration_limit": "Too many devices or connection attempts. Try again later or remove an old device."
            case "storage_unavailable": "Could not save the connection. Please try again."
            case "invalid_invitation": "This setup code is invalid, expired, or already used."
            case "daily_limit": "Today’s online dictation allowance has been reached. Try local Whisper or retry tomorrow."
            case "busy", "rate_limited": "Online dictation is busy. Please retry shortly."
            case "attempt_limit": "This recording has reached its online retry limit. Try local Whisper."
            case "result_expired": "The server’s copy has expired. Your recording is still available for local Whisper."
            case "invalid_audio": "Record between a tenth of a second and 60 seconds of speech."
            case "provider_limit": "OpenAI’s usage limit was reached. Retry later or use local Whisper."
            case "provider_connection", "interrupted": "The connection to OpenAI was interrupted. Retry starts another attempt."
            case "provider_error": "OpenAI could not transcribe this recording. Retry or use local Whisper."
            case "timeout": "Transcription is taking longer than expected. Retry to retrieve the result."
            default: "Online dictation is unavailable. Your recording is saved; retry or use local Whisper."
            }
        }
    }
}

private final class NoTranscriptionRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                               willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                               completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

#if os(iOS)
/// A revocable gateway credential, never an OpenAI API key. Protected shared storage
/// lets the containing app connect the keyboard without embedding credentials in the build.
enum OnlineDictationCredentialStore {
    private static var url: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: SharedDictationStore.appGroupIdentifier)?
            .appendingPathComponent("OnlineDictation", isDirectory: true).appendingPathComponent("device.json")
    }
    static var credential: OnlineTranscriptionClient.Credential? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(OnlineTranscriptionClient.Credential.self, from: data)
    }
    static func save(_ credential: OnlineTranscriptionClient.Credential) throws {
        guard let url else { throw OnlineTranscriptionClient.Failure(code: "storage_unavailable") }
        try writeProtected(JSONEncoder().encode(credential), to: url)
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent().appendingPathComponent("registration-token"))
    }
    static func registrationToken() throws -> String {
        guard let url else { throw OnlineTranscriptionClient.Failure(code: "storage_unavailable") }
        let pending = url.deletingLastPathComponent().appendingPathComponent("registration-token")
        if FileManager.default.fileExists(atPath: pending.path) {
            return try String(contentsOf: pending, encoding: .utf8)
        }
        let token = OnlineTranscriptionClient.makeRegistrationToken()
        try writeProtected(Data(token.utf8), to: pending)
        return token
    }
    private static func writeProtected(_ data: Data, to url: URL) throws {
        var directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete])
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    static func disconnect() {
        if let url {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent().appendingPathComponent("registration-token"))
        }
    }
}
#endif
