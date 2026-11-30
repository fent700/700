import Foundation
import simd

/// How the player's view looks this frame (`AtmosphereTechnique.Vision`):
/// - always: a slight softness toward the frame edges and a very slight shade
///   along the bottom edge, both a touch stronger at speed (dynamic, smoothed)
/// - a hit: a short dark-red flash at the edges, a moment of extra blur
/// - low health (below 50 %): colour drains, the edges turn dark red and blur,
///   and they close in on every heartbeat, faster the closer to death
/// - wasted: almost black and white
///
/// Render thread.
struct PlayerVision {
    private var shade: Float = 0.12
    private var blur: Float = 0.2
    private var low: Float = 0
    private var beatClock: Float = 0
    private var wheel: Float = 0
    private var focus: Float = 0

    mutating func update(deltaTime dt: Float, health: Float, sinceDamage: Float, dead: Bool,
                         speedKmh: Float, driving: Bool, aiming: Bool, focusing: Bool,
                         fade: Float = 0, wheelOpen: Bool = false) -> AtmosphereTechnique.Vision {
        let step = min(max(dt, 0), 0.1)
        func approach(_ value: inout Float, _ target: Float, rate: Float) {
            value += (target - value) * min(step * rate, 1)
        }
        let speed = min(abs(speedKmh) / 160, 1)
        approach(&shade, 0.12 + (driving ? 0.1 * speed : 0) + (aiming ? 0.05 : 0), rate: 2)
        approach(&blur, 0.13 + (driving ? 0.2 * speed : 0) - (aiming || focusing ? 0.08 : 0), rate: 2.5)

        let fraction = health / PlayerVitals.maxHealth
        let lowTarget: Float = dead ? 1 : smoothstep(0.5, 0.1, fraction)
        approach(&low, lowTarget, rate: 3)

        // Heartbeat: a double thump ("lub-dub"), 70 → 125 bpm as health falls.
        let bpm = 70 + 55 * low
        beatClock = (beatClock + step * bpm / 60).truncatingRemainder(dividingBy: 1)
        let lub = exp(-pow((beatClock - 0.08) / 0.05, 2))
        let dub = exp(-pow((beatClock - 0.3) / 0.06, 2)) * 0.6
        let beat = low * (lub + dub)

        let flash = sinceDamage < 0.45 ? 1 - sinceDamage / 0.45 : 0

        var vision = AtmosphereTechnique.Vision()
        vision.bottomShade = shade
        vision.edgeBlur = min(blur + 0.55 * low + 0.35 * flash, 1)
        vision.desaturate = dead ? 0.9 : min(0.78 * low + 0.15 * flash, 0.85)
        vision.red = min(0.68 * low * (0.8 + 0.2 * beat) + 0.45 * flash, 0.9)
        vision.pulse = min(beat, 1)
        vision.flash = flash
        vision.fade = fade
        // Weapon wheel: the world goes soft and a little grey behind it.
        // Per-frame easing: the game clock is slowed right when these turn on.
        wheel += ((wheelOpen ? 1 : 0) - wheel) * 0.25
        vision.fullBlur = wheel
        vision.desaturate = max(vision.desaturate, 0.35 * wheel)
        // Focus: grey world (eases in over ~0.3 s).
        focus += ((focusing ? 1 : 0) - focus) * 0.2
        vision.focusGrey = focus
        return vision
    }

    private func smoothstep(_ edge0: Float, _ edge1: Float, _ x: Float) -> Float {
        let t = min(max((x - edge0) / (edge1 - edge0), 0), 1)
        return t * t * (3 - 2 * t)
    }
}
