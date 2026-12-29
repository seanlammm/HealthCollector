import SwiftUI

@main
@MainActor
struct HealthCollectorApp: App {
    @UIApplicationDelegateAdaptor(HealthCollectorAppDelegate.self) private var appDelegate
    @State private var app = AppState()

    var body: some Scene {
        WindowGroup {
            RootView(app: app)
        }
    }
}
