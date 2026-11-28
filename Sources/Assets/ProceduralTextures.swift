import CoreGraphics
import Foundation
import UIKit
import simd

/// Small generated textures for things the downloaded sets don't cover: pastel
/// window facades, glass curtain walls, palm fronds, grass, sand, water ripples
/// and the time-of-day sky used for IBL. Pixel buffers + CGImage, safe off the main thread.
enum ProceduralTextures {

    // MARK: - Pixel helpers

    private struct Canvas {
        let width: Int
        let height: Int
        var pixels: [UInt8]

        init(width: Int, height: Int, fill: SIMD3<Float> = .zero) {
            self.width = width
            self.height = height
            pixels = [UInt8](repeating: 255, count: width * height * 4)
            for i in 0..<(width * height) { set(i % width, i / width, fill) }
        }

        mutating func set(_ x: Int, _ y: Int, _ color: SIMD3<Float>) {
            guard x >= 0, y >= 0, x < width, y < height else { return }
            let i = (y * width + x) * 4
            let c = simd_clamp(color, SIMD3<Float>(repeating: 0), SIMD3<Float>(repeating: 1)) * 255
            pixels[i] = UInt8(c.x)
            pixels[i + 1] = UInt8(c.y)
            pixels[i + 2] = UInt8(c.z)
            pixels[i + 3] = 255
        }

        mutating func fillRect(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int, _ color: (Int, Int) -> SIMD3<Float>) {
            for y in max(y0, 0)..<min(y1, height) {
                for x in max(x0, 0)..<min(x1, width) { set(x, y, color(x, y)) }
            }
        }

        func image() -> UIImage? {
            let data = Data(pixels) as CFData
            guard let provider = CGDataProvider(data: data),
                  let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let cgImage = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                        bytesPerRow: width * 4, space: space,
                                        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                        provider: provider, decode: nil, shouldInterpolate: true,
                                        intent: .defaultIntent) else { return nil }
            return UIImage(cgImage: cgImage)
        }
    }

    private static func rgb(_ color: UIColor) -> SIMD3<Float> {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        return SIMD3<Float>(Float(r), Float(g), Float(b))
    }

    // MARK: - Facades

    /// Maps for a 2×2-bay facade tile (6 m wide × 6.4 m tall).
    struct FacadeMaps {
        let albedo: UIImage?
        let emission: UIImage?
        let roughness: UIImage?
    }

    /// Stucco wall with four framed windows; `litWindows` (0...3) glow warm.
    static func facade(wall: UIColor, trim: UIColor, litWindows: Set<Int>, seed: UInt64) -> FacadeMaps {
        var rng = SeededGenerator(seed: seed)
        let size = 256, bay = 128
        let wallColor = rgb(wall), trimColor = rgb(trim)
        var albedo = Canvas(width: size, height: size, fill: wallColor)
        var emission = Canvas(width: size, height: size)
        var rough = Canvas(width: size, height: size, fill: SIMD3<Float>(repeating: 0.85))

        for y in 0..<size {
            for x in 0..<size {
                let speck = Float.random(in: -0.035...0.035, using: &rng)
                albedo.set(x, y, wallColor + SIMD3<Float>(repeating: speck))
            }
        }
        for by in 0..<2 {
            for bx in 0..<2 {
                let ox = bx * bay, oy = by * bay
                let lit = litWindows.contains(by * 2 + bx)
                // Frame, glass, sill (image y grows downward; v = -height in UVs keeps it upright).
                albedo.fillRect(ox + 20, oy + 22, ox + 108, oy + 104) { _, _ in trimColor }
                rough.fillRect(ox + 20, oy + 22, ox + 108, oy + 104) { _, _ in SIMD3<Float>(repeating: 0.5) }
                albedo.fillRect(ox + 26, oy + 28, ox + 102, oy + 98) { _, y in
                    let t = Float(y - oy - 28) / 70
                    let sky = SIMD3<Float>(0.55, 0.68, 0.82), deep = SIMD3<Float>(0.08, 0.14, 0.22)
                    return lit ? SIMD3<Float>(0.95, 0.78, 0.52) : simd_mix(sky, deep, SIMD3<Float>(repeating: t))
                }
                rough.fillRect(ox + 26, oy + 28, ox + 102, oy + 98) { _, _ in SIMD3<Float>(repeating: 0.07) }
                if lit {
                    emission.fillRect(ox + 26, oy + 28, ox + 102, oy + 98) { _, _ in SIMD3<Float>(1.0, 0.72, 0.42) }
                }
                albedo.fillRect(ox + 16, oy + 104, ox + 112, oy + 110) { _, _ in trimColor * 1.05 }
                // Mullion
                albedo.fillRect(ox + 62, oy + 28, ox + 66, oy + 98) { _, _ in trimColor }
            }
        }
        return FacadeMaps(albedo: albedo.image(), emission: emission.image(), roughness: rough.image())
    }

    /// Curtain-wall glass grid (2×2 bays) with a few lit panes.
    static func glassTower(tint: UIColor, seed: UInt64) -> FacadeMaps {
        var rng = SeededGenerator(seed: seed)
        let size = 256
        let glass = rgb(tint)
        var albedo = Canvas(width: size, height: size, fill: glass)
        var emission = Canvas(width: size, height: size)
        var rough = Canvas(width: size, height: size, fill: SIMD3<Float>(repeating: 0.06))
        let mullion = SIMD3<Float>(0.75, 0.78, 0.8)

        for y in 0..<size {
            let t = Float(y % 128) / 128
            for x in 0..<size {
                albedo.set(x, y, glass * (1.15 - 0.35 * t))
            }
        }
        for k in stride(from: 0, to: size, by: 64) {
            albedo.fillRect(k, 0, k + 4, size) { _, _ in mullion }
            rough.fillRect(k, 0, k + 4, size) { _, _ in SIMD3<Float>(repeating: 0.4) }
        }
        for k in stride(from: 0, to: size, by: 128) {
            albedo.fillRect(0, k, size, k + 10) { _, _ in mullion * 0.9 }
            rough.fillRect(0, k, size, k + 10) { _, _ in SIMD3<Float>(repeating: 0.45) }
        }
        for row in 0..<2 {
            for col in 0..<4 where Float.random(in: 0...1, using: &rng) < 0.3 {
                emission.fillRect(col * 64 + 6, row * 128 + 14, col * 64 + 62, row * 128 + 124) { _, _ in
                    SIMD3<Float>(0.9, 0.82, 0.62)
                }
            }
        }
        return FacadeMaps(albedo: albedo.image(), emission: emission.image(), roughness: rough.image())
    }

    // MARK: - Vegetation & ground

    /// Palm frond: leaflet stripes either side of a pale midrib (u across, v along).
    static func frond() -> UIImage? {
        let w = 64, h = 256
        var canvas = Canvas(width: w, height: h)
        for y in 0..<h {
            for x in 0..<w {
                let u = Float(x) / Float(w - 1), v = Float(y) / Float(h - 1)
                let distance = abs(u - 0.5) * 2
                let stripe = 0.5 + 0.5 * sin((v * 40 + distance * 6) * Float.pi)
                var color = simd_mix(SIMD3<Float>(0.16, 0.36, 0.08), SIMD3<Float>(0.36, 0.55, 0.14),
                                     SIMD3<Float>(repeating: stripe * 0.7 + 0.15))
                color *= 1 - 0.25 * v
                if distance < 0.06 { color = SIMD3<Float>(0.62, 0.66, 0.32) }
                canvas.set(x, y, color)
            }
        }
        return canvas.image()
    }

    /// Two-tone value noise for grass / sand.
    static func noise(dark: SIMD3<Float>, light: SIMD3<Float>, seed: UInt64, size: Int = 256) -> UIImage? {
        var rng = SeededGenerator(seed: seed)
        let cells = 32
        var lattice = [Float](repeating: 0, count: (cells + 1) * (cells + 1))
        for i in 0..<lattice.count { lattice[i] = Float.random(in: 0...1, using: &rng) }
        func value(_ x: Float, _ y: Float) -> Float {
            let x0 = Int(x) % cells, y0 = Int(y) % cells
            let fx = x - Float(Int(x)), fy = y - Float(Int(y))
            let a = lattice[y0 * (cells + 1) + x0], b = lattice[y0 * (cells + 1) + x0 + 1]
            let c = lattice[(y0 + 1) * (cells + 1) + x0], d = lattice[(y0 + 1) * (cells + 1) + x0 + 1]
            let sx = fx * fx * (3 - 2 * fx), sy = fy * fy * (3 - 2 * fy)
            return (a * (1 - sx) + b * sx) * (1 - sy) + (c * (1 - sx) + d * sx) * sy
        }
        var canvas = Canvas(width: size, height: size)
        for y in 0..<size {
            for x in 0..<size {
                let fx = Float(x) / Float(size) * Float(cells), fy = Float(y) / Float(size) * Float(cells)
                let n = 0.6 * value(fx, fy) + 0.4 * Float.random(in: 0...1, using: &rng)
                canvas.set(x, y, simd_mix(dark, light, SIMD3<Float>(repeating: n)))
            }
        }
        return canvas.image()
    }

    /// Tileable ripple normal map for water.
    static func waterNormal(size: Int = 256) -> UIImage? {
        var canvas = Canvas(width: size, height: size)
        let k = 2 * Float.pi / Float(size)
        let waves: [(Float, Float, Float)] = [(3, 1, 0.9), (-2, 4, 0.6), (5, -3, 0.35), (-7, -6, 0.2)]
        for y in 0..<size {
            for x in 0..<size {
                var dx: Float = 0, dy: Float = 0
                for (fx, fy, amp) in waves {
                    let phase = (fx * Float(x) + fy * Float(y)) * k
                    dx += amp * fx * cos(phase) * 0.05
                    dy += amp * fy * cos(phase) * 0.05
                }
                let n = simd_normalize(SIMD3<Float>(-dx, -dy, 1))
                canvas.set(x, y, n * 0.5 + 0.5)
            }
        }
        return canvas.image()
    }

    // MARK: - Sky

    /// Equirectangular sky for image-based lighting (and the background when
    /// the procedural sky dome is unavailable), matching SkyDome.metal's
    /// gradient and sun scattering for one moment of the day. Cheap at the
    /// small sizes used for IBL (256×128 ≈ 3 ms on one core).
    static func environmentSky(palette: SkyPalette, toSun: SIMD3<Float>, sunVisibility: Float,
                               width: Int = 256, height: Int = 128) -> UIImage? {
        var canvas = Canvas(width: width, height: height)
        let sunDir = simd_normalize(toSun)
        let g: Float = 0.76
        for y in 0..<height {
            let latitude = (0.5 - (Float(y) + 0.5) / Float(height)) * Float.pi
            let up = sin(latitude)
            let above = max(up, 0)
            let horizonWeight = pow(1 - above, 3.2)
            var base = simd_mix(palette.zenith, palette.horizon, SIMD3<Float>(repeating: horizonWeight))
            if up < 0 {
                base = simd_mix(palette.horizon, palette.ground, SIMD3<Float>(repeating: min(-up * 5, 1)))
            }
            for x in 0..<width {
                let longitude = ((Float(x) + 0.5) / Float(width) - 0.5) * 2 * Float.pi
                let dir = SIMD3<Float>(cos(latitude) * sin(longitude), up, -cos(latitude) * cos(longitude))
                let cosTheta = simd_dot(dir, sunDir)
                let mie = (1 - g * g) / (4 * Float.pi * pow(max(1 + g * g - 2 * g * cosTheta, 0.0001), 1.5))
                let rayleigh = 0.75 * (1 + cosTheta * cosTheta)
                let scatter = (mie * palette.mie + 0.06 * rayleigh * horizonWeight) * sunVisibility
                // Broad soft glow instead of a disk: IBL is heavily prefiltered anyway.
                let glow = pow(max(cosTheta, 0), 24) * 0.8 * sunVisibility
                canvas.set(x, y, base + palette.sun * (scatter + glow))
            }
        }
        return canvas.image()
    }

    static func color(_ rgb: SIMD3<Float>) -> UIColor {
        UIColor(red: CGFloat(rgb.x), green: CGFloat(rgb.y), blue: CGFloat(rgb.z), alpha: 1)
    }
}
