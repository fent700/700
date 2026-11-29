import Foundation
import simd

/// Hand-off for the light shafts (screen-space god rays): the game loop writes
/// where the sun is on screen and how strong the shafts should be; the MetalFX
/// backend reads it after rendering the frame and runs `DisplayGradePass`'s
/// shaft pass. Same thread in practice (SceneKit calls the game loop from
/// inside the backend's render call); locked anyway.
final class LightShaftSource: @unchecked Sendable {
    struct State: Equatable {
        /// Sun position in texture coordinates (0…1, origin top-left); may lie off screen.
        var sun = SIMD2<Float>(0.5, 0.3)
        /// Linear colour × strength; zero = no shafts.
        var color = SIMD3<Float>(0, 0, 0)
    }

    static let shared = LightShaftSource()

    private let lock = NSLock()
    private var state = State()

    func set(_ newState: State) { lock.withLock { state = newState } }
    func get() -> State { lock.withLock { state } }
}
