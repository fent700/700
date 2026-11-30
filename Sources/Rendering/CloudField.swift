import Foundation
import simd

/// The sky's cumulus layer evaluated on the CPU, so lighting knows when a cloud
/// is over the sun. Same integer hash, value noise and fbm as `SkyDome.metal`
/// (bit-for-bit hash, so the cloud you see crossing the sun is the one that
/// dims the light), sampled at a few points round the sun disc.
enum CloudField {
    /// Integer hash of a lattice point → 0 … 1 (matches `gda_hash`).
    static func hash(_ x: Float, _ y: Float) -> Float {
        let ix = Int32(max(min(x, 1_000_000), -1_000_000)) &+ 32768
        let iy = Int32(max(min(y, 1_000_000), -1_000_000)) &+ 32768
        let qx = UInt32(bitPattern: ix), qy = UInt32(bitPattern: iy)
        var h = (qx &* 1_597_334_677) ^ (qy &* 3_812_015_801)
        h = (h ^ (h >> 16)) &* 0x7feb_352d
        h = (h ^ (h >> 15)) &* 0x846c_a68b
        h ^= h >> 16
        return Float(h) * (1.0 / 4_294_967_295.0)
    }

    static func noise(_ p: SIMD2<Float>) -> Float {
        let i = SIMD2<Float>(p.x.rounded(.down), p.y.rounded(.down))
        let f = p - i
        let u = f * f * (3 - 2 * f)
        let a = hash(i.x, i.y), b = hash(i.x + 1, i.y), c = hash(i.x, i.y + 1), d = hash(i.x + 1, i.y + 1)
        let ab = a + (b - a) * u.x
        let cd = c + (d - c) * u.x
        return ab + (cd - ab) * u.y
    }

    static func fbm(_ start: SIMD2<Float>, octaves: Int) -> Float {
        var p = start
        var sum: Float = 0, amplitude: Float = 0.5, norm: Float = 0
        for _ in 0..<max(octaves, 1) {
            sum += amplitude * noise(p)
            norm += amplitude
            p = p * 2.03 + SIMD2<Float>(17.1, 9.2)
            amplitude *= 0.5
        }
        return sum / max(norm, 0.0001) * 0.9375
    }

    /// Cumulus density (0 … 1, before opacity) looking along `direction`.
    static func density(direction: SIMD3<Float>, time t: Float, coverage: Float, octaves: Int) -> Float {
        let up = direction.y
        guard up > 0 else { return 0 }
        let horizonFade = smoothstep(0.02, 0.22, up)
        let uv = SIMD2<Float>(direction.x, direction.z) / (up + 0.12) * 0.7
        let a = fbm(uv + SIMD2<Float>(t, t * 0.35), octaves: octaves)
        let b = fbm(uv * 2.4 + SIMD2<Float>(-t * 1.6, t * 0.8), octaves: max(octaves - 1, 1))
        let shape = a * 0.7 + b * 0.3
        let d = (shape - (1 - coverage)) / max(coverage * 0.6, 0.05)
        return min(max(d, 0), 1) * horizonFade
    }

    /// How much of the sun is behind cloud: 0 clear … ~0.85 (cloud opacity).
    static func sunOcclusion(toSun: SIMD3<Float>, time: Float, coverage: Float, octaves: Int,
                             opacity: Float) -> Float {
        let sun = simd_normalize(toSun)
        guard sun.y > 0 else { return 0 }
        // Centre plus four points ~1.5° out: a soft edge as a cloud slides across.
        let side = simd_normalize(simd_cross(sun, SIMD3<Float>(0, 1, 0) + SIMD3<Float>(0.0001, 0, 0)))
        let lift = simd_normalize(simd_cross(side, sun))
        let r: Float = 0.026
        var total = density(direction: sun, time: time, coverage: coverage, octaves: octaves) * 2
        for offset in [side * r, -side * r, lift * r, -lift * r] {
            total += density(direction: simd_normalize(sun + offset), time: time, coverage: coverage, octaves: octaves)
        }
        return total / 6 * opacity
    }

    private static func smoothstep(_ e0: Float, _ e1: Float, _ x: Float) -> Float {
        let t = min(max((x - e0) / (e1 - e0), 0), 1)
        return t * t * (3 - 2 * t)
    }
}
