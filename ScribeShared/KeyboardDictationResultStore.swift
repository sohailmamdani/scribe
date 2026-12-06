import Foundation

/// Direct keyboard results use their own namespace: the containing app may
/// still publish Whisper status while the keyboard's recognizer is finishing.
struct KeyboardDictationResult: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let text: String
    let documentID: String?
    let createdAt: Date

    func canInsertAutomatically(documentID: String?, hostIsActive: Bool) -> Bool {
        hostIsActive && self.documentID != nil && self.documentID == documentID
    }
}

struct KeyboardDictationResultStore {
    private let defaults: UserDefaults?
    private static let pendingKey = "keyboard.direct.pending"
    private static let historyKey = "keyboard.direct.history"

    init(defaults: UserDefaults? = UserDefaults(suiteName: SharedDictationStore.appGroupIdentifier)) {
        self.defaults = defaults
    }

    var pending: KeyboardDictationResult? {
        guard let data = defaults?.data(forKey: Self.pendingKey) else { return nil }
        return try? JSONDecoder().decode(KeyboardDictationResult.self, from: data)
    }

    var history: [KeyboardDictationResult] {
        guard let data = defaults?.data(forKey: Self.historyKey) else { return [] }
        return (try? JSONDecoder().decode([KeyboardDictationResult].self, from: data)) ?? []
    }

    @discardableResult
    func save(_ text: String, documentID: String?) -> KeyboardDictationResult {
        let result = KeyboardDictationResult(id: UUID(), text: text, documentID: documentID, createdAt: Date())
        defaults?.set(try? JSONEncoder().encode(result), forKey: Self.pendingKey)
        defaults?.set(try? JSONEncoder().encode(Array(([result] + history).prefix(50))), forKey: Self.historyKey)
        return result
    }

    func consume(_ id: UUID) {
        guard pending?.id == id else { return }
        defaults?.removeObject(forKey: Self.pendingKey)
    }
}
