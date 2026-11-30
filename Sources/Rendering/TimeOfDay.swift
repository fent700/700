import Foundation
import simd

/// Colours and light levels for one moment of the day. Interpolated between keyframes.
struct SkyPalette {
    var zenith: SIMD3<Float>
    var horizon: SIMD3<Float>
    var ground: SIMD3<Float>
    var sun: SIMD3<Float>
    /// Directional light intensity (SceneKit lumens) while the sun is up.
    var sunIntensity: Float
    var ambient: SIMD3<Float>
    var ambientIntensity: Float
    var iblIntensity: Float
    var cloudLit: SIMD3<Float>
    var cloudShade: SIMD3<Float>
    var stars: Float
    /// Strength of forward (Mie) scattering around the sun.
    var mie: Float

    static func mix(_ a: SkyPalette, _ b: SkyPalette, _ t: Float) -> SkyPalette {
        func m(_ x: SIMD3<Float>, _ y: SIMD3<Float>) -> SIMD3<Float> { simd_mix(x, y, SIMD3<Float>(repeating: t)) }
        func f(_ x: Float, _ y: Float) -> Float { x + (y - x) * t }
        return SkyPalette(zenith: m(a.zenith, b.zenith), horizon: m(a.horizon, b.horizon), ground: m(a.ground, b.ground),
                          sun: m(a.sun, b.sun), sunIntensity: f(a.sunIntensity, b.sunIntensity),
                          ambient: m(a.ambient, b.ambient), ambientIntensity: f(a.ambientIntensity, b.ambientIntensity),
                          iblIntensity: f(a.iblIntensity, b.iblIntensity),
                          cloudLit: m(a.cloudLit, b.cloudLit), cloudShade: m(a.cloudShade, b.cloudShade),
                          stars: f(a.stars, b.stars), mie: f(a.mie, b.mie))
    }
}

/// Uniform block for Sources/Shaders/SkyDome.metal (`GDASkyUniforms`). Only
/// float4 fields, so the Swift and Metal layouts match exactly (16-byte stride each).
struct SkyUniforms {
    var toSun: SIMD4<Float>        // xyz toward the sun, w visibility 0...1
    var zenith: SIMD4<Float>
    var horizon: SIMD4<Float>
    var ground: SIMD4<Float>
    var sunColor: SIMD4<Float>     // w: angular radius of the disk (radians)
    var cloudLit: SIMD4<Float>     // w: coverage 0...1
    var cloudShade: SIMD4<Float>   // w: opacity
    var params: SIMD4<Float>       // x time (s), y cloud speed, z stars, w mie strength
    var shaping: SIMD4<Float>      // x horizon sharpness, y exposure, z cloud fbm octaves, w unused
}

/// Game clock driving the sun path, sky colours, lights, fog and IBL.
///
/// Sun rises over the ocean (+X) around 06:00, arcs south and sets in the west
/// around 19:30. `advance` runs on SceneKit's render thread; `state()` and
/// `skyUniforms()` may be read from SceneKit's buffer-binding block, so access
/// is lock-protected.
final class TimeOfDay: @unchecked Sendable {
    struct State {
        let hour: Float
        let palette: SkyPalette
        /// Unit vector toward the sun (may point below the horizon).
        let toSun: SIMD3<Float>
        let sunVisibility: Float
        /// Direction the key light travels (sun by day, moon by night).
        let lightTravel: SIMD3<Float>
        let lightColor: SIMD3<Float>
        let lightIntensity: Float
        let seconds: Float
        /// Cloud cover 0.15 (a few puffs) … 0.8 (mostly overcast), drifting over minutes.
        var coverage: Float = 0.48
        /// How much of the sun is behind cloud right now, 0 … ~0.85.
        var sunOcclusion: Float = 0
    }

    private let lock = NSLock()
    private var currentHour: Float
    private var seconds: Float = 0
    private let hoursPerSecond: Float
    private let cycles: Bool
    /// fbm octaves per cloud layer in SkyDome.metal (thermal governor: 5 → 3 → 2).
    private var cloudOctaves: Float = 5
    /// Cached sun occlusion (re-evaluated ~10 times a second) and smoothed.
    private var sunOcclusion: Float = 0
    private var occlusionAge: Float = 99
    static let cloudSpeed: Float = 0.006
    static let cloudOpacity: Float = 0.85

    /// Weather: cover drifts slowly between scattered cumulus and nearly overcast.
    static func coverage(at seconds: Float) -> Float {
        let c = 0.44 + 0.2 * sin(seconds * 0.0021) + 0.11 * sin(seconds * 0.0057 + 1.3)
        return min(max(c, 0.15), 0.8)
    }

    init(startHour: Float, dayLengthMinutes: Float, cycles: Bool) {
        currentHour = startHour.truncatingRemainder(dividingBy: 24)
        hoursPerSecond = 24 / max(dayLengthMinutes * 60, 1)
        self.cycles = cycles
    }

    var hour: Float { lock.withLock { currentHour } }

    /// Jumps the clock (screenshot tour / debugging).
    func setHour(_ hour: Float) {
        lock.withLock { currentHour = hour.truncatingRemainder(dividingBy: 24) }
    }

    func setCloudOctaves(_ octaves: Int) {
        lock.withLock { cloudOctaves = Float(min(max(octaves, 1), 6)) }
    }

    func advance(by deltaTime: Float) {
        let (hour, time, octaves, age) = lock.withLock { () -> (Float, Float, Float, Float) in
            seconds = (seconds + deltaTime).truncatingRemainder(dividingBy: 100_000)
            if cycles {
                currentHour = (currentHour + deltaTime * hoursPerSecond).truncatingRemainder(dividingBy: 24)
            }
            occlusionAge += deltaTime
            return (currentHour, seconds, cloudOctaves, occlusionAge)
        }
        guard age > 0.1 else { return }
        // Is a cloud in front of the sun? (Same field the sky draws.)
        let target = CloudField.sunOcclusion(toSun: TimeOfDay.sunDirection(at: hour), time: time * TimeOfDay.cloudSpeed,
                                             coverage: TimeOfDay.coverage(at: time), octaves: Int(octaves + 0.5),
                                             opacity: TimeOfDay.cloudOpacity)
        lock.withLock {
            occlusionAge = 0
            sunOcclusion += (target - sunOcclusion) * 0.35
        }
    }

    func state() -> State {
        let (hour, time) = lock.withLock { (currentHour, seconds) }
        let palette = TimeOfDay.palette(at: hour)
        let toSun = TimeOfDay.sunDirection(at: hour)
        let visibility = TimeOfDay.smoothstep(-0.04, 0.06, toSun.y)

        // Key light: the sun while it's up, a cool moon otherwise.
        let sunLux = palette.sunIntensity * visibility
        let moonLux: Float = 90 * (1 - visibility)
        let lightTravel: SIMD3<Float>
        let lightColor: SIMD3<Float>
        if sunLux >= moonLux {
            lightTravel = -toSun
            lightColor = palette.sun
        } else {
            lightTravel = -simd_normalize(SIMD3<Float>(-toSun.x, 0.55, -toSun.z))
            lightColor = SIMD3<Float>(0.55, 0.65, 1.0)
        }
        let occlusion = lock.withLock { sunOcclusion }
        var state = State(hour: hour, palette: palette, toSun: toSun, sunVisibility: visibility,
                          lightTravel: lightTravel, lightColor: lightColor,
                          lightIntensity: max(sunLux, moonLux), seconds: time)
        state.coverage = TimeOfDay.coverage(at: time)
        state.sunOcclusion = occlusion * visibility
        return state
    }

    func skyUniforms() -> SkyUniforms {
        let s = state()
        let p = s.palette
        let octaves = lock.withLock { cloudOctaves }
        return SkyUniforms(toSun: SIMD4<Float>(s.toSun, s.sunVisibility),
                           zenith: SIMD4<Float>(p.zenith, 0),
                           horizon: SIMD4<Float>(p.horizon, 0),
                           ground: SIMD4<Float>(p.ground, 0),
                           sunColor: SIMD4<Float>(p.sun, 0.012),
                           cloudLit: SIMD4<Float>(p.cloudLit, s.coverage),
                           cloudShade: SIMD4<Float>(p.cloudShade, TimeOfDay.cloudOpacity),
                           params: SIMD4<Float>(s.seconds, TimeOfDay.cloudSpeed, p.stars, p.mie),
                           shaping: SIMD4<Float>(3.2, 1.0, octaves, 0))
    }

    // MARK: - Sun path

    /// 06:00 sunrise in the east (+X), 19:30 sunset in the west, peak ≈ 70°.
    static func sunDirection(at hour: Float) -> SIMD3<Float> {
        let dayFraction = (hour - 6) / 13.5                     // 0 at sunrise, 1 at sunset
        let theta = dayFraction * Float.pi
        let elevation = 70 * Float.pi / 180 * sin(theta)        // negative at night
        let horizontal = simd_normalize(SIMD3<Float>(cos(theta), 0, -0.9 * sin(theta) - 0.0001))
        return simd_normalize(horizontal * cos(elevation) + SIMD3<Float>(0, sin(elevation), 0))
    }

    // MARK: - Palette keyframes

    private static func c(_ r: Float, _ g: Float, _ b: Float) -> SIMD3<Float> { SIMD3<Float>(r, g, b) }

    private static let night = SkyPalette(
        zenith: c(0.01, 0.015, 0.045), horizon: c(0.06, 0.07, 0.14), ground: c(0.02, 0.02, 0.03),
        sun: c(1.0, 0.6, 0.4), sunIntensity: 0, ambient: c(0.3, 0.35, 0.47), ambientIntensity: 150,
        iblIntensity: 0.38, cloudLit: c(0.12, 0.13, 0.2), cloudShade: c(0.04, 0.045, 0.07), stars: 0.9, mie: 0.1)
    private static let preDawn = SkyPalette(
        zenith: c(0.08, 0.1, 0.26), horizon: c(0.6, 0.38, 0.42), ground: c(0.1, 0.08, 0.1),
        sun: c(1.0, 0.55, 0.35), sunIntensity: 0, ambient: c(0.44, 0.43, 0.55), ambientIntensity: 170,
        iblIntensity: 0.5, cloudLit: c(0.75, 0.5, 0.5), cloudShade: c(0.25, 0.2, 0.3), stars: 0.3, mie: 0.6)
    private static let sunrise = SkyPalette(
        zenith: c(0.25, 0.42, 0.75), horizon: c(1.0, 0.7, 0.5), ground: c(0.35, 0.3, 0.3),
        sun: c(1.0, 0.75, 0.5), sunIntensity: 1000, ambient: c(0.62, 0.63, 0.78), ambientIntensity: 220,
        iblIntensity: 0.9, cloudLit: c(1.0, 0.82, 0.7), cloudShade: c(0.45, 0.4, 0.5), stars: 0, mie: 0.9)
    private static let day = SkyPalette(
        zenith: c(0.16, 0.4, 0.85), horizon: c(0.62, 0.78, 0.95), ground: c(0.4, 0.4, 0.42),
        sun: c(1.0, 0.96, 0.9), sunIntensity: 1900, ambient: c(0.63, 0.7, 0.86), ambientIntensity: 300,
        iblIntensity: 1.2, cloudLit: c(1.0, 1.0, 1.0), cloudShade: c(0.6, 0.65, 0.75), stars: 0, mie: 0.45)
    private static let afternoon = SkyPalette(
        zenith: c(0.2, 0.4, 0.8), horizon: c(0.85, 0.8, 0.8), ground: c(0.45, 0.4, 0.4),
        sun: c(1.0, 0.9, 0.75), sunIntensity: 1700, ambient: c(0.66, 0.67, 0.8), ambientIntensity: 270,
        iblIntensity: 1.15, cloudLit: c(1.0, 0.95, 0.88), cloudShade: c(0.58, 0.58, 0.68), stars: 0, mie: 0.6)
    private static let golden = SkyPalette(
        zenith: c(0.16, 0.26, 0.55), horizon: c(1.0, 0.72, 0.5), ground: c(0.62, 0.46, 0.46),
        sun: c(1.0, 0.8, 0.58), sunIntensity: 1500, ambient: c(0.68, 0.63, 0.7), ambientIntensity: 240,
        iblIntensity: 1.1, cloudLit: c(1.0, 0.75, 0.6), cloudShade: c(0.5, 0.38, 0.5), stars: 0, mie: 1.0)
    private static let sunset = SkyPalette(
        zenith: c(0.1, 0.14, 0.36), horizon: c(0.98, 0.45, 0.35), ground: c(0.4, 0.25, 0.28),
        sun: c(1.0, 0.5, 0.3), sunIntensity: 700, ambient: c(0.6, 0.54, 0.6), ambientIntensity: 250,
        iblIntensity: 0.95, cloudLit: c(0.95, 0.45, 0.4), cloudShade: c(0.3, 0.2, 0.35), stars: 0.05, mie: 1.25)
    private static let dusk = SkyPalette(
        zenith: c(0.04, 0.05, 0.13), horizon: c(0.3, 0.22, 0.28), ground: c(0.08, 0.07, 0.07),
        sun: c(1.0, 0.45, 0.3), sunIntensity: 0, ambient: c(0.42, 0.43, 0.54), ambientIntensity: 215,
        iblIntensity: 0.65, cloudLit: c(0.35, 0.22, 0.32), cloudShade: c(0.1, 0.08, 0.14), stars: 0.45, mie: 0.4)

    private static let keyframes: [(Float, SkyPalette)] = [
        (0, night), (5.3, night), (6.0, preDawn), (7.0, sunrise), (10.0, day), (15.5, afternoon),
        (18.0, golden), (19.4, sunset), (20.3, dusk), (21.5, night), (24, night)
    ]

    static func palette(at hour: Float) -> SkyPalette {
        let h = (hour.truncatingRemainder(dividingBy: 24) + 24).truncatingRemainder(dividingBy: 24)
        for k in 0..<(keyframes.count - 1) {
            let (h0, p0) = keyframes[k]
            let (h1, p1) = keyframes[k + 1]
            if h >= h0 && h <= h1 {
                let t = h1 > h0 ? (h - h0) / (h1 - h0) : 0
                return SkyPalette.mix(p0, p1, t)
            }
        }
        return night
    }

    static func smoothstep(_ edge0: Float, _ edge1: Float, _ x: Float) -> Float {
        let t = min(max((x - edge0) / (edge1 - edge0), 0), 1)
        return t * t * (3 - 2 * t)
    }
}
