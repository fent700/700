import Foundation
import simd

/// Global tunables, kept in one place so they're easy to find.
enum GameConfig {
    /// Fixed render/update rate for the SceneKit viewport.
    static let targetFramesPerSecond = 30

    /// SceneKit's built-in statistics overlay. Off by default now that the HUD
    /// has its own FPS / memory readout; turn on for draw-call details.
    static let showsStatistics = false

    /// Side length of the square ground plane / play area (metres).
    static let worldSize: Float = 400

    /// Fixed light direction baked into the test block's custom shader
    /// (`kSunTravelDirection` in Sources/Shaders/TestBlock.metal). The real sun
    /// now moves with the time of day (Sources/Rendering/TimeOfDay.swift).
    static let sunTravelDirection = SIMD3<Float>(0.8, -0.35, 0.3)

    /// Time of day at launch (hours, 0 ... 24). 17.6 = golden hour.
    static let timeOfDayStartHour: Float = 17.6
    /// Real-time minutes per full 24-hour game day.
    static let dayLengthMinutes: Float = 48
    /// false freezes the clock at `timeOfDayStartHour`.
    static let timeOfDayCycles = true
}
