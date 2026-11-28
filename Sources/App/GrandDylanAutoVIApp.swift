import SwiftUI

/// App entry point. SwiftUI owns the window and the HUD; the game itself
/// renders inside `GameViewController` (UIKit + SceneKit), bridged in by `GameView`.
@main
struct GrandDylanAutoVIApp: App {
    /// Supplies the landscape-only orientation mask at the window level.
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            GameRootView()
        }
    }
}
