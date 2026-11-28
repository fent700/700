import Foundation

/// Signed smallest rotation (radians, -π ... π) that takes angle `a` to angle `b`.
func shortestAngle(from a: Float, to b: Float) -> Float {
    let delta = b - a
    return atan2(sin(delta), cos(delta))
}

/// Frame-rate independent interpolation factor for exponential smoothing:
/// `value += (target - value) * smoothingFactor(sharpness, dt)`.
func smoothingFactor(_ sharpness: Float, _ deltaTime: Float) -> Float {
    1 - exp(-sharpness * deltaTime)
}

/// -1, 0 or 1.
func signum(_ value: Float) -> Float {
    value > 0 ? 1 : (value < 0 ? -1 : 0)
}

func clamp(_ value: Float, _ range: ClosedRange<Float>) -> Float {
    min(max(value, range.lowerBound), range.upperBound)
}
