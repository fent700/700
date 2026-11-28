import SwiftUI

/// SwiftUI wrapper around the SceneKit viewport.
///
/// SwiftUI's own `SceneView` is deprecated as of iOS 26, so the viewport is a
/// plain `SCNView` owned by `GameViewController` and bridged in here.
struct GameView: UIViewControllerRepresentable {
    let session: GameSession

    func makeUIViewController(context: Context) -> GameViewController {
        GameViewController(session: session)
    }

    func updateUIViewController(_ uiViewController: GameViewController, context: Context) {
        // The game drives itself; input arrives through `session.input`.
    }
}
