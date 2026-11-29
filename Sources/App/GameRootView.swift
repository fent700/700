import SwiftUI

/// SceneKit viewport with the touch HUD layered on top.
struct GameRootView: View {
    @State private var session = GameSession()

    var body: some View {
        ZStack {
            GameView(session: session)
                .ignoresSafeArea()
            HUDView(input: session.input, model: session.hud, minimap: session.minimap, overlay: session.overlay)
        }
        .background(Color.black)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .defersSystemGestures(on: .all)
    }
}
