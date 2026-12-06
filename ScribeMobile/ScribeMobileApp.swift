import SwiftUI

@main
struct ScribeMobileApp: App {
    @StateObject private var coordinator = DictationCoordinator()
    @State private var showsKeyboardSetup = false
    @State private var onlineSetupCode = ""
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            MobileContentView(coordinator: coordinator)
                .sheet(isPresented: $showsKeyboardSetup) {
                    NavigationStack {
                        KeyboardSettingsView(initialSetupCode: onlineSetupCode)
                            .id(onlineSetupCode)
                            .toolbar {
                                ToolbarItem(placement: .confirmationAction) {
                                    Button("Done") { showsKeyboardSetup = false }
                                }
                            }
                    }
                }
                .onOpenURL { url in
                    if url.scheme == "scribe", url.host == "online-setup",
                       let code = url.fragment, code.count == 64, code.allSatisfy(\.isHexDigit) {
                        onlineSetupCode = code
                        coordinator.prepareForKeyboardSetup()
                        showsKeyboardSetup = true
                    } else if url.scheme == "scribe", url.host == "keyboard-setup" {
                        onlineSetupCode = ""
                        coordinator.prepareForKeyboardSetup()
                        showsKeyboardSetup = true
                    } else {
                        Task { await coordinator.handle(url: url) }
                    }
                }
                .task {
                    coordinator.importKeyboardHistory()
                    // Claim and acknowledge the keyboard request before model
                    // loading so a cold launch never looks like a lost tap.
                    // Native model loading is lazy: opening settings or pairing
                    // online dictation must not start a multi-GB model download.
                    _ = await coordinator.handlePendingKeyboardRequest()
                }
                .onChange(of: scenePhase) { _, newPhase in
                    guard newPhase == .active else { return }
                    coordinator.importKeyboardHistory()
                    Task {
                        let handledKeyboardRequest = await coordinator.handlePendingKeyboardRequest()
                        if !handledKeyboardRequest, coordinator.hasLoadedModel, !showsKeyboardSetup,
                           !SharedKeyboardPreferencesStore().preferences.recordInKeyboard {
                            // A CPU fallback is scoped to the live background
                            // session. Returning to Scribe restores Large-v3.
                            await coordinator.prepareModel()
                        }
                    }
                }
        }
    }
}
