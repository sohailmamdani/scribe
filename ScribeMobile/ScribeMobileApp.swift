import SwiftUI

@main
struct ScribeMobileApp: App {
    @StateObject private var coordinator = DictationCoordinator()
    @State private var showsKeyboardSetup = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            MobileContentView(coordinator: coordinator)
                .sheet(isPresented: $showsKeyboardSetup) {
                    NavigationStack {
                        KeyboardSettingsView()
                            .toolbar {
                                ToolbarItem(placement: .confirmationAction) {
                                    Button("Done") { showsKeyboardSetup = false }
                                }
                            }
                    }
                }
                .onOpenURL { url in
                    if url.scheme == "scribe", url.host == "keyboard-setup" {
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
                    let handledKeyboardRequest = await coordinator.handlePendingKeyboardRequest()
                    if !handledKeyboardRequest {
                        await coordinator.prepareModel()
                    }
                }
                .onChange(of: scenePhase) { _, newPhase in
                    guard newPhase == .active else { return }
                    coordinator.importKeyboardHistory()
                    Task {
                        let handledKeyboardRequest = await coordinator.handlePendingKeyboardRequest()
                        if !handledKeyboardRequest {
                            // A CPU fallback is scoped to the live background
                            // session. Returning to Scribe restores Large-v3.
                            await coordinator.prepareModel()
                        }
                    }
                }
        }
    }
}
