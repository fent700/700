import Foundation
import simd

/// Display-space colour-grading tables for `DisplayGradePass` (a `size`³ RGBA8
/// 3D LUT, red fastest, then green, then blue). Foundation + simd only, so the
/// CI smoke render can build the same tables on macOS.
///
/// Why not `SCNCamera.colorGrading`: SceneKit indexes that LUT with linear-light
/// colour and no half-texel correction (measured in the CI smoke render), so the
/// darkest ~1.5 % of linear range (sRGB 0–33) clamps to the first entry and an
/// identity LUT crushes shadows by up to ~20/255. The grade pass samples a real
/// 3D texture in display space after tone mapping, so identity is exact.
///
/// `filmic()` is an ACES-inspired display grade applied after SceneKit's HDR
/// exposure and tone mapping:
/// - S-curve contrast with a soft toe (blacks lifted ~0.6 %, so dusk shadows
///   never crush) and a gentle shoulder
/// - highlights roll toward white (ACES-style desaturation near clipping),
///   so a low sun or neon blooms instead of clipping to a flat hue
/// - a light split tone: warm highlights, slightly teal shadows (coastal look)
/// - +6 % saturation in the midtones
enum ColorGrading {
    static let size = 32

    static func identity() -> [UInt8] {
        table { $0 }
    }

    static func filmic() -> [UInt8] {
        table { c in
            let weights = SIMD3<Float>(0.2126, 0.7152, 0.0722)
            let luma = simd_dot(c, weights)
            // Contrast around mid-grey with a soft toe and shoulder.
            func curve(_ x: Float) -> Float {
                let s = x * x * (3 - 2 * x)
                return 0.006 + 0.988 * (x + 0.22 * (s - x))
            }
            var graded = SIMD3<Float>(curve(c.x), curve(c.y), curve(c.z))
            let gradedLuma = simd_dot(graded, weights)
            // Midtone saturation up, highlights desaturate toward white.
            let midtones = 1 - abs(luma - 0.5) * 2
            let saturation = 1 + 0.06 * midtones - 0.3 * max(luma - 0.8, 0) / 0.2
            graded = SIMD3<Float>(repeating: gradedLuma) + (graded - SIMD3<Float>(repeating: gradedLuma)) * saturation
            // Split tone.
            let shadow = max(0.35 - luma, 0) / 0.35
            let highlight = max(luma - 0.55, 0) / 0.45
            graded += SIMD3<Float>(-0.004, 0.004, 0.012) * shadow + SIMD3<Float>(0.018, 0.008, -0.01) * highlight
            return graded
        }
    }

    /// Entry (r, g, b) holds `transform` of the display colour (r, g, b) / (size − 1).
    /// The shader samples at `c · (N−1)/N + 0.5/N`, so entries sit on texel centres.
    static func table(_ transform: (SIMD3<Float>) -> SIMD3<Float>) -> [UInt8] {
        let n = size
        var bytes = [UInt8](repeating: 255, count: n * n * n * 4)
        for b in 0..<n {
            for g in 0..<n {
                for r in 0..<n {
                    let input = SIMD3<Float>(Float(r), Float(g), Float(b)) / Float(n - 1)
                    let output = simd_clamp(transform(input), SIMD3<Float>(repeating: 0), SIMD3<Float>(repeating: 1))
                    let i = ((b * n + g) * n + r) * 4
                    bytes[i] = UInt8((output.x * 255).rounded())
                    bytes[i + 1] = UInt8((output.y * 255).rounded())
                    bytes[i + 2] = UInt8((output.z * 255).rounded())
                }
            }
        }
        return bytes
    }
}
