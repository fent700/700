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

    /// Maps for a 4×4-bay facade tile (12 m wide × 12.8 m tall, four floors).
    struct FacadeMaps {
        let albedo: UIImage?
        let emission: UIImage?
        let roughness: UIImage?
    }

    /// What one lit room looks like through its window.
    private struct Interior {
        var light: SIMD3<Float>
        /// Peak emission (kept under ~0.8 so windows read as rooms, not light panels).
        var brightness: Float
        var curtains: Bool
        var blinds: Bool
        var curtainTint: SIMD3<Float>
    }

    private static func randomInterior(using rng: inout SeededGenerator) -> Interior {
        let tones: [(SIMD3<Float>, Float)] = [
            (SIMD3<Float>(1.0, 0.7, 0.42), 0.4),      // warm incandescent
            (SIMD3<Float>(0.98, 0.86, 0.68), 0.25),   // soft white
            (SIMD3<Float>(0.78, 0.86, 0.95), 0.15),   // cool fluorescent
            (SIMD3<Float>(0.5, 0.6, 0.98), 0.08),     // TV glow
            (SIMD3<Float>(0.75, 0.45, 0.25), 0.12)    // dim lamp
        ]
        var pick = Float.random(in: 0 ..< 1, using: &rng)
        var light = tones[0].0
        for (tone, weight) in tones {
            if pick < weight { light = tone; break }
            pick -= weight
        }
        let curtainTints: [SIMD3<Float>] = [SIMD3<Float>(0.9, 0.85, 0.75), SIMD3<Float>(0.75, 0.35, 0.3),
                                            SIMD3<Float>(0.35, 0.55, 0.6), SIMD3<Float>(0.85, 0.7, 0.4)]
        return Interior(light: light,
                        brightness: Float.random(in: 0.38 ... 0.78, using: &rng),
                        curtains: Float.random(in: 0 ... 1, using: &rng) < 0.35,
                        blinds: Float.random(in: 0 ... 1, using: &rng) < 0.22,
                        curtainTint: curtainTints[Int.random(in: 0 ..< curtainTints.count, using: &rng)])
    }

    /// Emission inside a lit window at (u, v) ∈ [0, 1]² (v = 0 at the top):
    /// a ceiling light that falls off toward the sill, darker room corners,
    /// curtains at the sides, optional blinds.
    private static func roomGlow(_ room: Interior, u: Float, v: Float, y: Int) -> SIMD3<Float> {
        let ceiling = 1.0 - 0.55 * pow(v, 0.8)
        let side = abs(u - 0.5) * 2
        let vignette = 1.0 - 0.4 * side * side
        var glow = room.light * (room.brightness * ceiling * vignette)
        if room.curtains, side > 0.62 {
            glow = room.curtainTint * room.light * (room.brightness * 0.32 * ceiling)
        }
        if room.blinds, y % 3 == 0 {
            glow *= 0.45
        }
        return glow
    }

    /// Stucco wall with 16 framed windows (4 floors × 4 bays). About `litFraction`
    /// of them are lit rooms, each with its own light colour, falloff and
    /// curtains or blinds, instead of identical flat yellow panels.
    static func facade(wall: UIColor, trim: UIColor, litFraction: Float, seed: UInt64) -> FacadeMaps {
        var rng = SeededGenerator(seed: seed)
        let size = 256, bay = 64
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
        let sky = SIMD3<Float>(0.55, 0.68, 0.82), deep = SIMD3<Float>(0.08, 0.14, 0.22)
        for by in 0..<4 {
            for bx in 0..<4 {
                let ox = bx * bay, oy = by * bay
                let lit = Float.random(in: 0 ... 1, using: &rng) < litFraction
                let room = randomInterior(using: &rng)
                let glassTint = Float.random(in: 0.9 ... 1.08, using: &rng)
                // Frame, glass, sill (image y grows downward; v = -height in UVs keeps it upright).
                albedo.fillRect(ox + 10, oy + 11, ox + 54, oy + 52) { _, _ in trimColor }
                rough.fillRect(ox + 10, oy + 11, ox + 54, oy + 52) { _, _ in SIMD3<Float>(repeating: 0.5) }
                albedo.fillRect(ox + 13, oy + 14, ox + 51, oy + 49) { x, y in
                    let v = Float(y - oy - 14) / 35
                    let reflection = simd_mix(sky, deep, SIMD3<Float>(repeating: v)) * glassTint
                    guard lit else { return reflection }
                    // By day a lit room only tints the glass a little.
                    let u = Float(x - ox - 13) / 38
                    let interior = roomGlow(room, u: u, v: v, y: y) * 0.9
                    return simd_mix(reflection, interior, SIMD3<Float>(repeating: 0.3))
                }
                rough.fillRect(ox + 13, oy + 14, ox + 51, oy + 49) { _, _ in SIMD3<Float>(repeating: 0.07) }
                if lit {
                    emission.fillRect(ox + 13, oy + 14, ox + 51, oy + 49) { x, y in
                        roomGlow(room, u: Float(x - ox - 13) / 38, v: Float(y - oy - 14) / 35, y: y)
                    }
                }
                albedo.fillRect(ox + 8, oy + 52, ox + 56, oy + 55) { _, _ in trimColor * 1.05 }
                // Mullion
                albedo.fillRect(ox + 31, oy + 14, ox + 33, oy + 49) { _, _ in trimColor }
                emission.fillRect(ox + 31, oy + 14, ox + 33, oy + 49) { _, _ in SIMD3<Float>(repeating: 0) }
            }
        }
        return FacadeMaps(albedo: albedo.image(), emission: emission.image(), roughness: rough.image())
    }

    /// Curtain-wall glass grid with a few lit office floors (ceiling falloff,
    /// varied colour temperature, some panes dimmer than others).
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
        for row in 0..<2 {
            for col in 0..<4 where Float.random(in: 0...1, using: &rng) < 0.3 {
                let warm = Float.random(in: 0 ... 1, using: &rng)
                let light = simd_mix(SIMD3<Float>(0.8, 0.86, 0.95), SIMD3<Float>(0.95, 0.8, 0.58),
                                     SIMD3<Float>(repeating: warm))
                let level = Float.random(in: 0.35 ... 0.7, using: &rng)
                let x0 = col * 64 + 6, y0 = row * 128 + 14
                emission.fillRect(x0, y0, col * 64 + 62, row * 128 + 124) { x, y in
                    let v = Float(y - y0) / 110
                    let u = abs(Float(x - x0) / 56 - 0.5) * 2
                    return light * (level * (1 - 0.5 * pow(v, 0.9)) * (1 - 0.3 * u * u))
                }
            }
        }
        for k in stride(from: 0, to: size, by: 64) {
            albedo.fillRect(k, 0, k + 4, size) { _, _ in mullion }
            rough.fillRect(k, 0, k + 4, size) { _, _ in SIMD3<Float>(repeating: 0.4) }
            emission.fillRect(k, 0, k + 4, size) { _, _ in SIMD3<Float>(repeating: 0) }
        }
        for k in stride(from: 0, to: size, by: 128) {
            albedo.fillRect(0, k, size, k + 10) { _, _ in mullion * 0.9 }
            rough.fillRect(0, k, size, k + 10) { _, _ in SIMD3<Float>(repeating: 0.45) }
            emission.fillRect(0, k, size, k + 10) { _, _ in SIMD3<Float>(repeating: 0) }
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
    /// gradient and sun scattering for one moment of the day, plus a city
    /// skyline band around the horizon: building silhouettes whose faces light
    /// up warm when the sun is behind the viewer, and at night windows and a
    /// few neon signs. That's what car paint, glass and wet roads reflect, so
    /// hoods show sky and sunset while doors and windows pick up the city.
    /// 512×256 ≈ 12 ms on one background core.
    static func environmentSky(palette: SkyPalette, toSun: SIMD3<Float>, sunVisibility: Float,
                               width: Int = 256, height: Int = 128, skyline: Bool = true) -> UIImage? {
        var canvas = Canvas(width: width, height: height)
        let sunDir = simd_normalize(toSun)
        let sunFlat = simd_normalize(SIMD3<Float>(sunDir.x, 0, sunDir.z) + SIMD3<Float>(0.0001, 0, 0))
        let g: Float = 0.76
        let night = 1 - sunVisibility
        let skylineHeights = skyline ? skylineProfile(columns: width) : []
        let silhouette = palette.horizon * 0.22 + palette.ground * 0.35 + palette.ambient * 0.04
        let warmWindow = SIMD3<Float>(1.0, 0.72, 0.42)
        let neon: [SIMD3<Float>] = [SIMD3<Float>(1.0, 0.25, 0.65), SIMD3<Float>(0.25, 0.9, 1.0),
                                    SIMD3<Float>(0.75, 0.4, 1.0)]
        // Overhead "softbox" spots: bright patches high in the sky (cloud
        // breaks by day, street-light glow at night) so glossy paint and chrome
        // always carry a few crisp highlights instead of reading as flat grey.
        let spots: [SIMD3<Float>] = [SIMD3<Float>(0.3, 0.9, -0.3), SIMD3<Float>(-0.5, 0.8, 0.33),
                                     SIMD3<Float>(0.1, 0.75, 0.65), SIMD3<Float>(-0.2, 0.95, -0.25),
                                     SIMD3<Float>(0.62, 0.7, 0.35)].map { simd_normalize($0) }
        let spotColor = simd_mix(SIMD3<Float>(1.0, 0.97, 0.92), SIMD3<Float>(1.0, 0.7, 0.42),
                                 SIMD3<Float>(repeating: night)) * (0.55 + 0.25 * sunVisibility)
        for y in 0..<height {
            let latitude = (0.5 - (Float(y) + 0.5) / Float(height)) * Float.pi
            let up = sin(latitude)
            let above = max(up, 0)
            let horizonWeight = pow(1 - above, 3.2)
            var base = simd_mix(palette.zenith, palette.horizon, SIMD3<Float>(repeating: horizonWeight))
            if up < 0 {
                base = simd_mix(palette.horizon, palette.ground, SIMD3<Float>(repeating: min(-up * 5, 1)))
            }
            let latitudeDegrees = latitude * 180 / Float.pi
            for x in 0..<width {
                let longitude = ((Float(x) + 0.5) / Float(width) - 0.5) * 2 * Float.pi
                let dir = SIMD3<Float>(cos(latitude) * sin(longitude), up, -cos(latitude) * cos(longitude))

                if skyline, latitudeDegrees > -3, latitudeDegrees < skylineHeights[x] {
                    // A building face seen in direction `dir` faces back toward the viewer:
                    // it's sunlit when the sun is behind the viewer.
                    let flat = SIMD3<Float>(dir.x, 0, dir.z)
                    let facing = max(-simd_dot(simd_normalize(flat + SIMD3<Float>(0.0001, 0, 0)), sunFlat), 0)
                    var color = silhouette + palette.sun * (0.32 * facing * sunVisibility)
                    // Windows: a coarse grid of cells, some lit at night, a few neon.
                    let cellX = Int(Float(x) / Float(width) * 360)
                    let cellY = Int((latitudeDegrees + 3) * 1.6)
                    let hash = ProceduralTextures.hash(cellX, cellY)
                    if (cellX + cellY) % 2 == 0 {
                        if hash < 0.32 {
                            color += warmWindow * (0.55 * night * (0.6 + 0.4 * hash / 0.32))
                        } else if hash > 0.975 {
                            color += neon[Int(hash * 1000) % neon.count] * (0.9 * night + 0.15)
                        }
                    }
                    canvas.set(x, y, color)
                    continue
                }

                let cosTheta = simd_dot(dir, sunDir)
                let mie = (1 - g * g) / (4 * Float.pi * pow(max(1 + g * g - 2 * g * cosTheta, 0.0001), 1.5))
                let rayleigh = 0.75 * (1 + cosTheta * cosTheta)
                let scatter = (mie * palette.mie + 0.06 * rayleigh * horizonWeight) * sunVisibility
                // Broad soft glow instead of a disk: IBL is heavily prefiltered anyway.
                let glow = pow(max(cosTheta, 0), 24) * 0.8 * sunVisibility
                var color = base + palette.sun * (scatter + glow)
                // Hot sunset band hugging the horizon (strongest toward the sun).
                let band = exp(-abs(latitudeDegrees) / 5) * (0.35 + 0.65 * max(cosTheta, 0)) * sunVisibility
                color += palette.sun * band * 0.55
                // Neon / city bounce just above and below the horizon: magenta and cyan.
                if latitudeDegrees < 10 {
                    let neonMix = 0.5 + 0.5 * sin(longitude * 5)
                    let neonColor = simd_mix(SIMD3<Float>(1.0, 0.2, 0.62), SIMD3<Float>(0.18, 0.85, 1.0),
                                             SIMD3<Float>(repeating: neonMix))
                    color += neonColor * (exp(-abs(latitudeDegrees - 2) / 4) * (0.08 + 0.42 * night))
                }
                for spot in spots {
                    let d = simd_dot(dir, spot)
                    color += spotColor * max(0, (d - 0.985) / 0.015)
                }
                canvas.set(x, y, color)
            }
        }
        return canvas.image()
    }

    /// Leaf cards for shrubs: a 2 × 2 atlas on a transparent background (alpha
    /// is the cutout mask). Cells: 0 bright tropical, 1 dark glossy,
    /// 2 green with magenta bougainvillea, 3 green with red hibiscus. Each cell
    /// is a fan of stems from the bottom centre carrying alternate leaves,
    /// lighter toward the top, with darker midribs.
    static func leafCards(size: Int = 512, seed: UInt64 = 41) -> UIImage? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format)
        var rng = SeededGenerator(seed: seed)
        func random(_ range: ClosedRange<CGFloat>) -> CGFloat { CGFloat(Float.random(in: Float(range.lowerBound)...Float(range.upperBound), using: &rng)) }
        let greens: [[(CGFloat, CGFloat, CGFloat)]] = [
            [(0.18, 0.46, 0.14), (0.27, 0.58, 0.18), (0.36, 0.66, 0.2)],
            [(0.08, 0.27, 0.1), (0.12, 0.36, 0.14), (0.18, 0.44, 0.17)],
            [(0.16, 0.4, 0.13), (0.22, 0.5, 0.16), (0.3, 0.58, 0.19)],
            [(0.12, 0.34, 0.12), (0.2, 0.45, 0.15), (0.28, 0.54, 0.17)]
        ]
        return renderer.image { context in
            let cg = context.cgContext
            let cell = CGFloat(size) / 2
            for c in 0..<4 {
                let ox = CGFloat(c % 2) * cell, oy = CGFloat(c / 2) * cell
                cg.saveGState()
                cg.clip(to: CGRect(x: ox, y: oy, width: cell, height: cell))
                let root = CGPoint(x: ox + cell / 2, y: oy + cell * 0.99)
                let stems = 9
                for stem in 0..<stems {
                    let lean = -1.2 + 2.4 * CGFloat(stem) / CGFloat(stems - 1) + random(-0.12...0.12)
                    let length = cell * random(0.62...0.92) * (1 - 0.25 * abs(lean) / 1.2)
                    let dir = CGPoint(x: sin(lean), y: -cos(lean))
                    var t: CGFloat = 0.12
                    var side: CGFloat = 1
                    while t < 1 {
                        let p = CGPoint(x: root.x + dir.x * length * t, y: root.y + dir.y * length * t)
                        let angle = lean - .pi / 2 + side * random(0.55...0.95)
                        let leafLength = cell * random(0.075...0.12) * (1.15 - 0.45 * t)
                        let leafWidth = leafLength * random(0.32...0.45)
                        let shade = greens[c][min(Int(t * 3), 2)]
                        let jitter = random(-0.04...0.04)
                        cg.saveGState()
                        cg.translateBy(x: p.x, y: p.y)
                        cg.rotate(by: angle)
                        let leaf = CGMutablePath()
                        leaf.move(to: .zero)
                        leaf.addQuadCurve(to: CGPoint(x: leafLength, y: 0), control: CGPoint(x: leafLength * 0.45, y: -leafWidth))
                        leaf.addQuadCurve(to: .zero, control: CGPoint(x: leafLength * 0.45, y: leafWidth))
                        cg.addPath(leaf)
                        cg.setFillColor(red: shade.0 + jitter, green: shade.1 + jitter, blue: shade.2 + jitter * 0.5, alpha: 1)
                        cg.fillPath()
                        cg.setStrokeColor(red: shade.0 * 0.6, green: shade.1 * 0.65, blue: shade.2 * 0.6, alpha: 1)
                        cg.setLineWidth(1)
                        cg.move(to: .zero)
                        cg.addLine(to: CGPoint(x: leafLength * 0.85, y: 0))
                        cg.strokePath()
                        cg.restoreGState()
                        side = -side
                        t += random(0.07...0.11)
                    }
                }
                if c >= 2 {
                    let blossoms = c == 2 ? 30 : 9
                    for _ in 0..<blossoms {
                        let center = CGPoint(x: ox + cell * random(0.15...0.85), y: oy + cell * random(0.12...0.7))
                        let petals = c == 2 ? 4 : 5
                        let petalSize = c == 2 ? cell * 0.028 : cell * 0.05
                        let color: (CGFloat, CGFloat, CGFloat) = c == 2 ? (0.86, random(0.12...0.22), 0.58) : (0.9, 0.1, 0.12)
                        let spin = random(0...(2 * .pi))
                        for k in 0..<petals {
                            let a = spin + CGFloat(k) * 2 * .pi / CGFloat(petals)
                            let petal = CGRect(x: center.x + cos(a) * petalSize * 0.7 - petalSize / 2,
                                               y: center.y + sin(a) * petalSize * 0.7 - petalSize / 2,
                                               width: petalSize, height: petalSize)
                            cg.setFillColor(red: color.0, green: color.1, blue: color.2, alpha: 1)
                            cg.fillEllipse(in: petal)
                        }
                        cg.setFillColor(red: 1, green: 0.85, blue: 0.4, alpha: 1)
                        cg.fillEllipse(in: CGRect(x: center.x - 1.5, y: center.y - 1.5, width: 3, height: 3))
                    }
                }
                cg.restoreGState()
            }
        }
    }

    /// Skyline height (degrees above the horizon) per equirect column: blocks of
    /// low-rise with a few towers, deterministic so it doesn't jump between refreshes.
    private static func skylineProfile(columns: Int) -> [Float] {
        var heights = [Float](repeating: 0, count: columns)
        var x = 0
        var block = 0
        while x < columns {
            let widthHash = hash(block, 7)
            let span = max(2, Int(Float(columns) * (0.006 + 0.018 * widthHash)))
            let tall = hash(block, 13) > 0.86
            let h = tall ? 9 + 9 * hash(block, 29) : 1.5 + 6 * hash(block, 31)
            for k in x..<min(x + span, columns) { heights[k] = h }
            x += span
            block += 1
        }
        return heights
    }

    private static func hash(_ a: Int, _ b: Int) -> Float {
        var v = UInt32(truncatingIfNeeded: a &* 73_856_093 ^ b &* 19_349_663)
        v ^= v >> 13
        v = v &* 0x5BD1_E995
        v ^= v >> 15
        return Float(v & 0xFFFF) / 65535
    }

    /// Soft white radial falloff (muzzle-flash halo), alpha in the colour for additive use.
    static func radialGlow(size: Int) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format)
        return renderer.image { context in
            let cg = context.cgContext
            cg.setFillColor(UIColor.black.cgColor)
            cg.fill(CGRect(x: 0, y: 0, width: size, height: size))
            let colors = [UIColor(red: 1, green: 0.85, blue: 0.55, alpha: 1).cgColor,
                          UIColor(red: 0.6, green: 0.35, blue: 0.1, alpha: 1).cgColor,
                          UIColor.black.cgColor] as CFArray
            guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors,
                                            locations: [0, 0.25, 1]) else { return }
            let center = CGPoint(x: CGFloat(size) / 2, y: CGFloat(size) / 2)
            cg.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center,
                                  endRadius: CGFloat(size) / 2, options: [])
        }
    }

    static func color(_ rgb: SIMD3<Float>) -> UIColor {
        UIColor(red: CGFloat(rgb.x), green: CGFloat(rgb.y), blue: CGFloat(rgb.z), alpha: 1)
    }
}
