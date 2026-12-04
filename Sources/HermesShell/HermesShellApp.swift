import SwiftUI

@main
public struct HermesShellApp: App {
    @StateObject private var app = AppState()

    public init() {
        SystemNotificationDeliverer.shared.install()
    }

    public var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(app)
                .tint(AppTheme.accent)
        }
    }
}
