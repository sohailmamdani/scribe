import XCTest
@testable import ScribeSharedCore

final class KeyboardPreferencesTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "KeyboardPreferencesTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testFreshStorePreservesExistingKeyboardBehavior() {
        let store = SharedKeyboardPreferencesStore(defaults: defaults)

        XCTAssertEqual(store.preferences, .standard)
        XCTAssertEqual(store.preferences.alternateHoldDelayMilliseconds, 650)
        XCTAssertEqual(store.preferences.symbolPageTapBehavior, .stayOnCurrentPage)
        XCTAssertEqual(store.preferences.symbolPageTapScope, .numbersAndSymbols)
    }

    func testDirectWhisperRequiresExplicitOptInAndDoesNotInheritTheOldSpeechSetting() {
        defaults.set(true, forKey: "keyboard.preferences.recordInKeyboard")
        let store = SharedKeyboardPreferencesStore(defaults: defaults)
        XCTAssertFalse(store.preferences.recordInKeyboard)
        var enabled = store.preferences
        enabled.recordInKeyboard = true
        store.preferences = enabled
        XCTAssertTrue(SharedKeyboardPreferencesStore(defaults: defaults).preferences.recordInKeyboard)
        store.reset()
        XCTAssertFalse(store.preferences.recordInKeyboard)
    }

    func testPreferencesRoundTrip() {
        let store = SharedKeyboardPreferencesStore(defaults: defaults)
        let expected = KeyboardPreferences(
            alternateSymbolsEnabled: false,
            alternateHoldDelayMilliseconds: 400,
            symbolPageTapBehavior: .returnToLetters,
            symbolPageTapScope: .symbolsOnly,
            keyPreviewsEnabled: false,
            hapticsEnabled: false,
            doubleSpacePeriodEnabled: false,
            slideToTypeEnabled: false
        )

        store.preferences = expected

        XCTAssertEqual(store.preferences, expected)
    }

    func testDelayIsClampedAtBothEnds() {
        let tooFast = KeyboardPreferences(
            alternateSymbolsEnabled: true,
            alternateHoldDelayMilliseconds: 10,
            symbolPageTapBehavior: .stayOnCurrentPage,
            symbolPageTapScope: .numbersAndSymbols,
            keyPreviewsEnabled: true,
            hapticsEnabled: true,
            doubleSpacePeriodEnabled: true
        )
        let tooSlow = KeyboardPreferences(
            alternateSymbolsEnabled: true,
            alternateHoldDelayMilliseconds: 9_000,
            symbolPageTapBehavior: .stayOnCurrentPage,
            symbolPageTapScope: .numbersAndSymbols,
            keyPreviewsEnabled: true,
            hapticsEnabled: true,
            doubleSpacePeriodEnabled: true
        )

        XCTAssertEqual(
            tooFast.alternateHoldDelayMilliseconds,
            KeyboardPreferences.alternateHoldDelayRange.lowerBound
        )
        XCTAssertEqual(
            tooSlow.alternateHoldDelayMilliseconds,
            KeyboardPreferences.alternateHoldDelayRange.upperBound
        )
    }

    func testUnknownSymbolBehaviorFallsBackSafely() {
        defaults.set("future-behavior", forKey: "keyboard.preferences.symbolPageTapBehavior")

        XCTAssertEqual(
            SharedKeyboardPreferencesStore(defaults: defaults).preferences.symbolPageTapBehavior,
            .stayOnCurrentPage
        )
    }

    func testUnknownSymbolScopeFallsBackSafely() {
        defaults.set("future-scope", forKey: "keyboard.preferences.symbolPageTapScope")

        XCTAssertEqual(
            SharedKeyboardPreferencesStore(defaults: defaults).preferences.symbolPageTapScope,
            .numbersAndSymbols
        )
    }

    func testResetRemovesOverrides() {
        let store = SharedKeyboardPreferencesStore(defaults: defaults)
        var changed = KeyboardPreferences.standard
        changed.hapticsEnabled = false
        changed.slideToTypeEnabled = false
        changed.symbolPageTapBehavior = .returnToLetters
        store.preferences = changed

        store.reset()

        XCTAssertEqual(store.preferences, .standard)
    }
}
