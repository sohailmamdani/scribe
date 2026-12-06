import SwiftUI

struct KeyboardSettingsView: View {
    private let store: SharedKeyboardPreferencesStore
    @StateObject private var whisperSetup = KeyboardWhisperSetup()
    @State private var preferences: KeyboardPreferences

    init(store: SharedKeyboardPreferencesStore = SharedKeyboardPreferencesStore()) {
        self.store = store
        _preferences = State(initialValue: store.preferences)
    }

    var body: some View {
        Form {
            Section {
                Toggle("Dictate without opening Scribe", isOn: Binding(
                    get: { preferences.recordInKeyboard },
                    set: { enabled in
                        if enabled {
                            Task {
                                if await whisperSetup.install() {
                                    preferences.recordInKeyboard = true
                                    persist()
                                }
                            }
                        } else {
                            preferences.recordInKeyboard = false
                            persist()
                        }
                    }
                ))
                .disabled(whisperSetup.isInstalling)
                if whisperSetup.isInstalling {
                    ProgressView(whisperSetup.message)
                } else if !whisperSetup.message.isEmpty {
                    Text(whisperSetup.message).font(.caption)
                }
                if whisperSetup.installed {
                    Button("Check or reinstall direct dictation model") {
                        Task { _ = await whisperSetup.install() }
                    }.disabled(whisperSetup.isInstalling)
                }
            } header: {
                Text("Direct dictation · Preview")
            } footer: {
                Text("Uses Whisper Base entirely on your iPhone, with no app switch. One-time 60 MB download; microphone and keyboard Full Access required. Record up to 60 seconds and keep the keyboard open while it transcribes. Base is less accurate than Large-v3; turn this off to use Scribe’s existing Large-v3 session flow.")
            }

            Section {
                Toggle(
                    "Alternate symbols",
                    isOn: binding(\.alternateSymbolsEnabled)
                )

                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Long-press delay")
                        Spacer()
                        Text(delayLabel)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(
                        value: delayBinding,
                        in: Double(KeyboardPreferences.alternateHoldDelayRange.lowerBound)...Double(
                            KeyboardPreferences.alternateHoldDelayRange.upperBound
                        ),
                        step: Double(KeyboardPreferences.alternateHoldDelayStep)
                    )
                    .disabled(!preferences.alternateSymbolsEnabled)
                    .accessibilityValue(delayLabel)
                }

                Picker(
                    "After tapping a symbol",
                    selection: binding(\.symbolPageTapBehavior)
                ) {
                    ForEach(KeyboardSymbolPageTapBehavior.allCases) { behavior in
                        Text(behavior.title).tag(behavior)
                    }
                }

                Picker(
                    "Apply to",
                    selection: binding(\.symbolPageTapScope)
                ) {
                    ForEach(KeyboardSymbolPageTapScope.allCases) { scope in
                        Text(scope.title).tag(scope)
                    }
                }
            } header: {
                Text("Symbols")
            } footer: {
                Text("Choose whether digits and symbols return to letters, or only symbols while 0–9 keep the 123 page open.")
            }

            Section("Typing") {
                Toggle("Slide to Type", isOn: binding(\.slideToTypeEnabled))
                Toggle("Key pop-up previews", isOn: binding(\.keyPreviewsEnabled))
                Toggle("Double-space period", isOn: binding(\.doubleSpacePeriodEnabled))
            }

            Section {
                Toggle("Keyboard haptics", isOn: binding(\.hapticsEnabled))
            } footer: {
                Text("Changes are picked up when the Scribe keyboard next becomes active.")
            }

            Section {
                Button("Restore Keyboard Defaults", role: .destructive) {
                    store.reset()
                    preferences = .standard
                }
            }
        }
        .navigationTitle("Keyboard Settings")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var delayLabel: String {
        String(format: "%.2f s", Double(preferences.alternateHoldDelayMilliseconds) / 1_000)
    }

    private var delayBinding: Binding<Double> {
        Binding(
            get: { Double(preferences.alternateHoldDelayMilliseconds) },
            set: { value in
                preferences.alternateHoldDelayMilliseconds = Int(value.rounded())
                persist()
            }
        )
    }

    private func binding<Value>(
        _ keyPath: WritableKeyPath<KeyboardPreferences, Value>
    ) -> Binding<Value> {
        Binding(
            get: { preferences[keyPath: keyPath] },
            set: { value in
                preferences[keyPath: keyPath] = value
                persist()
            }
        )
    }

    private func persist() {
        store.preferences = preferences
    }
}
