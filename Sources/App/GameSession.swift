import Foundation

/// Objects shared between the SwiftUI HUD and the SceneKit game.
final class GameSession {
    /// Written by the HUD (main thread), consumed by the game loop (render thread).
    let input = InputState()
    /// Written by the game loop, observed by the HUD.
    let hud = HUDModel()
    /// Written by the game loop every frame, polled by the minimap.
    let minimap = MinimapFeed()
    /// Focus markers and hit markers, written by the game loop every frame.
    let overlay = OverlayFeed()
}
