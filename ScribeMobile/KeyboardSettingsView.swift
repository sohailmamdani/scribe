import SwiftUI
import AVFoundation

struct KeyboardSettingsView: View {
    private let store: SharedKeyboardPreferencesStore
    @StateObject private var whisperSetup = KeyboardWhisperSetup()
    @State private var preferences: KeyboardPreferences
    @Environment(\.scenePhase) private var scenePhase
    @State private var connecting = false
    @State private var onlineMessage = ""
    @State private var onlineConnected = OnlineDictationCredentialStore.credential != nil

    init(store: SharedKeyboardPreferencesStore = SharedKeyboardPreferencesStore(), initialSetupCode: String = "") {
        self.store = store
        var initialPreferences = store.preferences
        if !initialSetupCode.isEmpty { initialPreferences.transcriptionProvider = .openAI }
        _preferences = State(initialValue: initialPreferences)
    }

    var body: some View {
        Form {
            Section {
                Picker("Transcription", selection: Binding(
                    get: { preferences.transcriptionProvider },
                    set: { provider in
                        preferences.transcriptionProvider = provider
                        preferences.recordInKeyboard = false
                        persist()
                    }
                )) {
                    ForEach(KeyboardTranscriptionProvider.allCases) { provider in
                        Text(provider.title).tag(provider)
                    }
                }.disabled(whisperSetup.isInstalling || connecting)
                if preferences.transcriptionProvider == .openAI {
                    if onlineConnected {
                        Label("Connected to online dictation", systemImage: "checkmark.circle")
                        Button("Disconnect this keyboard", role: .destructive) {
                            Task {
                                connecting = true
                                defer { connecting = false }
                                do {
                                    if let credential = OnlineDictationCredentialStore.credential {
                                        try await OnlineTranscriptionClient().disconnect(credential)
                                    }
                                    OnlineDictationCredentialStore.disconnect()
                                    onlineConnected = false
                                    preferences.recordInKeyboard = false
                                    preferences.transcriptionProvider = .localWhisper
                                    persist()
                                } catch { onlineMessage = "Could not disconnect from the service. Check your connection and retry." }
                            }
                        }.disabled(connecting)
                    } else {
                        if !connecting {
                            Button("Retry connection") { Task { await connectOnline() } }
                        }
                        Text("Scribe connects automatically when Tailscale is connected on this iPhone. No setup code or Mac is needed.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if connecting { ProgressView("Connecting…") }
                    if !onlineMessage.isEmpty { Text(onlineMessage).font(.caption) }
                }
                Toggle("Dictate without opening Scribe", isOn: Binding(
                    get: { preferences.recordInKeyboard },
                    set: { enabled in
                        if enabled {
                            Task {
                                let ready: Bool
                                if preferences.transcriptionProvider == .openAI {
                                    let granted = await AVAudioApplication.requestRecordPermission()
                                    ready = onlineConnected && granted
                                    if !ready { onlineMessage = "Connect online dictation and allow microphone access first." }
                                } else {
                                    ready = await whisperSetup.install()
                                }
                                if ready {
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
                .disabled(whisperSetup.isInstalling || connecting || (preferences.transcriptionProvider == .openAI && !onlineConnected))
                if whisperSetup.isInstalling {
                    ProgressView(whisperSetup.message)
                } else if preferences.transcriptionProvider == .localWhisper && !whisperSetup.message.isEmpty {
                    Text(whisperSetup.message).font(.caption)
                }
                if preferences.transcriptionProvider == .localWhisper && whisperSetup.installed {
                    Button("Check or reinstall direct dictation model") {
                        Task { _ = await whisperSetup.install() }
                    }.disabled(whisperSetup.isInstalling)
                }
            } header: {
                Text("Direct dictation · Preview")
            } footer: {
                if preferences.transcriptionProvider == .openAI {
                    Text("Sends recordings through your Scribe service to OpenAI for transcription. Connect Tailscale on your iPhone; internet, microphone, and keyboard Full Access are required. Audio is not stored by the Scribe server; transcripts are retained there for about 24 hours so Retry can recover a completed result. Record up to 60 seconds and keep the keyboard open. The re server must be online. No app switch required. Local Whisper remains available from the keyboard’s retry menu.")
                } else {
                    Text("Uses Whisper Base entirely on your iPhone, with no app switch. One-time 60 MB download; microphone and keyboard Full Access required. Record up to 60 seconds and keep the keyboard open while it transcribes. Base is less accurate than Large-v3; turn this off to use Scribe’s existing Large-v3 session flow.")
                }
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
        .task { await connectIfNeeded() }
        .onChange(of: preferences.transcriptionProvider) { _, _ in
            Task { await connectIfNeeded() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await connectIfNeeded() } }
        }
    }

    @MainActor private func connectIfNeeded() async {
        guard preferences.transcriptionProvider == .openAI, !onlineConnected else { return }
        await connectOnline()
    }

    @MainActor private func connectOnline() async {
        guard !connecting else { return }
        connecting = true
        onlineMessage = ""
        defer { connecting = false }
        guard await AVAudioApplication.requestRecordPermission() else {
            onlineMessage = "Allow microphone access in iOS Settings → Scribe."
            return
        }
        do {
            let credential = try await OnlineTranscriptionClient().register(token: OnlineDictationCredentialStore.registrationToken())
            try OnlineDictationCredentialStore.save(credential)
            onlineConnected = true
            preferences.transcriptionProvider = .openAI
            preferences.recordInKeyboard = true
            persist()
            onlineMessage = "Online dictation is ready."
        } catch {
            if !Task.isCancelled {
                onlineMessage = (error as? OnlineTranscriptionClient.Failure)?.localizedDescription ?? "Connect Tailscale on this iPhone, then retry. Scribe will also try again when you return from Tailscale."
            }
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
