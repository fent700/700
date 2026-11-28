import CoreGraphics
import Foundation
import simd

/// Colour-grading LUTs for `SCNCamera.colorGrading` (a 3D table laid out as a
/// horizontal strip of `size` slices, `size² × size` pixels, blue across slices).
/// CoreGraphics only, so the CI smoke render can use it on macOS.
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

    static func identity() -> CGImage? {
        makeLUT(transform: { $0 })
    }

    static func filmic() -> CGImage? {
        makeLUT(transform: { c in
            let luma = simd_dot(c, SIMD3<Float>(0.2126, 0.7152, 0.0722))
            // Contrast around mid-grey with a soft toe and shoulder.
            func curve(_ x: Float) -> Float {
                let s = x * x * (3 - 2 * x)
                return 0.006 + 0.988 * (x + 0.22 * (s - x))
            }
            var graded = SIMD3<Float>(curve(c.x), curve(c.y), curve(c.z))
            let gradedLuma = simd_dot(graded, SIMD3<Float>(0.2126, 0.7152, 0.0722))
            // Midtone saturation up, highlights desaturate toward white.
            let midtones = 1 - abs(luma - 0.5) * 2
            let saturation = 1 + 0.06 * midtones - 0.3 * max(luma - 0.8, 0) / 0.2
            graded = SIMD3<Float>(repeating: gradedLuma) + (graded - SIMD3<Float>(repeating: gradedLuma)) * saturation
            // Split tone.
            let shadow = max(0.35 - luma, 0) / 0.35
            let highlight = max(luma - 0.55, 0) / 0.45
            graded += SIMD3<Float>(-0.004, 0.004, 0.012) * shadow + SIMD3<Float>(0.018, 0.008, -0.01) * highlight
            return simd_clamp(graded, SIMD3<Float>(repeating: 0), SIMD3<Float>(repeating: 1))
        })
    }

    /// Strip layout: slice `b` occupies x ∈ [b·N, (b+1)·N); within it x = red, y = green.
    /// `flipGreen` and `colorSpace` exist so the CI smoke render can compare layouts.
    static func makeLUT(flipGreen: Bool = false, colorSpace: CFString = CGColorSpace.sRGB,
                        transform: (SIMD3<Float>) -> SIMD3<Float>) -> CGImage? {
        let n = size
        let width = n * n, height = n
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for b in 0..<n {
            for g in 0..<n {
                for r in 0..<n {
                    let input = SIMD3<Float>(Float(r), Float(g), Float(b)) / Float(n - 1)
                    let output = transform(input)
                    let row = flipGreen ? n - 1 - g : g
                    let i = (row * width + b * n + r) * 4
                    pixels[i] = UInt8((output.x * 255).rounded())
                    pixels[i + 1] = UInt8((output.y * 255).rounded())
                    pixels[i + 2] = UInt8((output.z * 255).rounded())
                }
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let space = CGColorSpace(name: colorSpace) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
