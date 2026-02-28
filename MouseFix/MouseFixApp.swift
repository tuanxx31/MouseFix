import SwiftUI

@main
struct MouseFixApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // Menu bar app does not need a regular window scene.
        Settings {
            EmptyView()
        }
    }
}
