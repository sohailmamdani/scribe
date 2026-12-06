import Foundation
import XCTest
@testable import ScribeSharedCore

final class OnlineTranscriptionTests: XCTestCase, @unchecked Sendable {
    private func client(_ handler: @escaping (URLRequest) throws -> (Int, String)) -> OnlineTranscriptionClient {
        TranscriptionURLProtocol.handler = handler
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TranscriptionURLProtocol.self]
        return OnlineTranscriptionClient(session: URLSession(configuration: configuration))
    }

    func testUploadUsesGatewayAndStableRecordingID() async throws {
        let recordingID = UUID(), retryID = UUID()
        let service = client { request in
            XCTAssertEqual(request.url?.host, "re.tail31901a.ts.net")
            XCTAssertEqual(request.url?.path, "/scribe/v1/transcriptions")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer device-token")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Recording-ID"), recordingID.uuidString.lowercased())
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Retry-ID"), retryID.uuidString.lowercased())
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Language"), "en")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/octet-stream")
            return (200, #"{"status":"completed","text":"Known transcript"}"#)
        }
        let text = try await service.transcribe(pcm: Data(repeating: 0, count: 32000), recordingID: recordingID,
                                               language: "en", credential: .init(token: "device-token", deviceID: "device"), retryID: retryID)
        XCTAssertEqual(text, "Known transcript")
    }

    func testProviderFailureDoesNotAutomaticallyRetryOrExposeServerMessage() async throws {
        let count = LockedCounter()
        let service = client { _ in count.increment(); return (502, #"{"error":"provider_error","message":"secret provider detail"}"#) }
        do {
            _ = try await service.transcribe(pcm: Data(repeating: 0, count: 32000), recordingID: UUID(), language: "auto",
                                             credential: .init(token: "device", deviceID: "device"))
            XCTFail("Expected failure")
        } catch {
            XCTAssertFalse(error.localizedDescription.contains("secret"))
            XCTAssertTrue(error.localizedDescription.contains("OpenAI"))
        }
        XCTAssertEqual(count.value, 1)
    }

    func testRejectsInvalidAudioBeforeUpload() async throws {
        let service = client { _ in XCTFail("Invalid audio must not leave device"); return (500, "{}") }
        for size in [0, 3199, OnlineTranscriptionClient.maximumBytes + 2] {
            do {
                _ = try await service.transcribe(pcm: Data(repeating: 0, count: size), recordingID: UUID(), language: "en",
                                                 credential: .init(token: "device", deviceID: "device"))
                XCTFail("Accepted invalid recording")
            } catch { XCTAssertEqual((error as? OnlineTranscriptionClient.Failure)?.code, "invalid_audio") }
        }
    }

    func testPairingValidatesInvitationAndReturnedCredential() async throws {
        let token = String(repeating: "a", count: 64)
        let service = client { request in
            XCTAssertEqual(request.url?.path, "/scribe/v1/pair")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            return (200, "{\"token\":\"\(token)\",\"device_id\":\"1234567890abcdef\"}")
        }
        let credential = try await service.pair(code: String(repeating: "b", count: 64))
        XCTAssertEqual(credential.token, token)
        do { _ = try await service.pair(code: "bad"); XCTFail("Invalid code accepted") }
        catch { XCTAssertEqual((error as? OnlineTranscriptionClient.Failure)?.code, "invalid_invitation") }
    }

    func testOldPreferencesStayLocalUntilExplicitChoice() {
        let suite = "OnlineTranscriptionTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "keyboard.preferences.whisperDirectEnabled")
        let store = SharedKeyboardPreferencesStore(defaults: defaults)
        XCTAssertTrue(store.preferences.recordInKeyboard)
        XCTAssertEqual(store.preferences.transcriptionProvider, .localWhisper)
        var preferences = store.preferences
        preferences.transcriptionProvider = .openAI
        store.preferences = preferences
        XCTAssertEqual(store.preferences.transcriptionProvider, .openAI)
        store.reset()
        XCTAssertEqual(store.preferences.transcriptionProvider, .localWhisper)
        XCTAssertFalse(store.preferences.recordInKeyboard)
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); defer { lock.unlock() }; count += 1 }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

private final class TranscriptionURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Int, String))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, body) = try Self.handler!(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
