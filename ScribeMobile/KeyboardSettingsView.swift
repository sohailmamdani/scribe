import AVFoundation
import Speech
import SwiftUI

struct KeyboardSettingsView: View {
    private let store: SharedKeyboardPreferencesStore
    @State private var preferences: KeyboardPreferences
    @State private var permissionMessage = ""
    @State private var requestingPermissions = false

    init(store: SharedKeyboardPreferencesStore = SharedKeyboardPreferencesStore()) {
        self.store = store
        _preferences = State(initialValue: store.preferences)
    }

    var body: some View {
        Form {
            Section {
                Toggle("Record in Keyboard", isOn: binding(\.recordInKeyboard))
                Button("Enable Keyboard Dictation") {
                    Task { await enableKeyboardDictation() }
                }
                .disabled(requestingPermissions)
                if !permissionMessage.isEmpty {
                    Text(permissionMessage).font(.footnote).foregroundStyle(.secondary)
                }
                if AVAudioApplication.shared.recordPermission == .denied
                    || SFSpeechRecognizer.authorizationStatus() == .denied {
                    Link("Open Scribe Permissions", destination: URL(string: UIApplication.openSettingsURLString)!)
                }
            } header: {
                Text("Dictation")
            } footer: {
                Text("Record in Keyboard uses Apple’s on-device speech recognition without switching apps. Audio stays on your device. Turn it off to use Scribe’s Whisper model and its app session. Microphone and speech access are needed once; Full Access must also be enabled for the keyboard.")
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

    @MainActor
    private func enableKeyboardDictation() async {
        requestingPermissions = true
        defer { requestingPermissions = false }
        let microphone = await AVAudioApplication.requestRecordPermission()
        let speech: SFSpeechRecognizerAuthorizationStatus = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        if microphone && speech == .authorized {
            preferences.recordInKeyboard = true
            persist()
            permissionMessage = "Ready. Return to your app and tap Dictate on the Scribe keyboard."
        } else {
            permissionMessage = "Microphone and speech access are required. Enable them in Settings → Scribe, or turn off Record in Keyboard to use Whisper."
        }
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
