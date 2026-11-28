import UIKit

/// Locks every window to landscape. This works together with the
/// UISupportedInterfaceOrientations keys in Config/Info.plist; SwiftUI's
/// hosting controller does not consult child view controllers for this.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        .landscape
    }
}
