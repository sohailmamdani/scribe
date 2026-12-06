import XCTest
@testable import ScribeSharedCore

final class KeyboardDictationResultTests: XCTestCase {
    func testAutomaticInsertionRequiresTheSameKnownForegroundDocument() {
        let result = KeyboardDictationResult(id: UUID(), text: "Hello.", documentID: "original", createdAt: Date())
        XCTAssertTrue(result.canInsertAutomatically(documentID: "original", hostIsActive: true))
        XCTAssertFalse(result.canInsertAutomatically(documentID: "another", hostIsActive: true))
        XCTAssertFalse(result.canInsertAutomatically(documentID: "original", hostIsActive: false))
        XCTAssertFalse(result.canInsertAutomatically(documentID: nil, hostIsActive: true))
        let unknown = KeyboardDictationResult(id: UUID(), text: "Hello.", documentID: nil, createdAt: Date())
        XCTAssertFalse(unknown.canInsertAutomatically(documentID: nil, hostIsActive: true))
    }

    func testRecoverySurvivesRecreationAndConsumptionPreservesHistory() throws {
        let suite = "KeyboardDictationResults.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let writer = KeyboardDictationResultStore(defaults: defaults)
        let saved = writer.save("A finished dictation.", documentID: "doc")
        let recreated = KeyboardDictationResultStore(defaults: defaults)
        XCTAssertEqual(recreated.pending, saved)
        recreated.consume(UUID())
        XCTAssertEqual(recreated.pending, saved, "A stale callback must not consume a newer result")
        recreated.consume(saved.id)
        XCTAssertNil(recreated.pending)
        XCTAssertEqual(recreated.history, [saved])
    }

    func testHistoryIsBoundedAndDoesNotReplaceWhisperStatus() throws {
        let suite = "KeyboardDictationResults.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let whisper = SharedDictationStore(defaults: defaults)
        whisper.publish(transcript: "Whisper result", for: "whisper", processID: "app")
        let status = whisper.status
        let direct = KeyboardDictationResultStore(defaults: defaults)
        for index in 0..<60 { direct.save("Dictation \(index)", documentID: "doc") }
        XCTAssertEqual(direct.history.count, 50)
        XCTAssertEqual(direct.history.first?.text, "Dictation 59")
        XCTAssertEqual(whisper.status, status)
    }
}
