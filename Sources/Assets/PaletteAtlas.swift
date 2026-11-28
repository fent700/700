import Foundation
import SceneKit
import UIKit
import simd

/// A tiny ramp texture: each row is one colour family, darker on the left
/// (shadowed base) and lighter on the right (sunlit tips). Geometry picks a row
/// and a shade through its UVs, so every colour variant of a prop shares one
/// material. Inside a batched chunk that's one draw call for all shrubs (or all
/// neon, all awnings, all road paint) instead of one per colour.
///
/// Rows are 4 texels tall and sampled at their centre with mipmapping off, so
/// neighbouring rows never bleed into each other even on tiny distant triangles.
/// `LODMaterials` folds atlas materials into far vertex-colour chunks by
/// sampling `linearColor(at:)` per vertex.
final class PaletteAtlas: @unchecked Sendable {
    struct Ramp {
        var dark: SIMD3<Float>
        var light: SIMD3<Float>

        init(_ dark: SIMD3<Float>, _ light: SIMD3<Float>) {
            self.dark = dark
            self.light = light
        }

        /// One flat colour.
        init(_ color: SIMD3<Float>) {
            dark = color
            light = color
        }
    }

    let rowCount: Int
    let width: Int
    private let rowHeight = 4
    private let ramps: [Ramp]
    private(set) var image: UIImage?

    /// Colours are display (sRGB) values, like the other generated textures.
    init(_ ramps: [Ramp], width: Int = 64) {
        self.ramps = ramps
        self.rowCount = max(ramps.count, 1)
        self.width = width
        let height = rowCount * rowHeight
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for row in 0..<rowCount {
            for x in 0..<width {
                let c = PaletteAtlas.color(ramps[row], shade: Float(x) / Float(max(width - 1, 1)))
                for y in (row * rowHeight)..<((row + 1) * rowHeight) {
                    let i = (y * width + x) * 4
                    pixels[i] = UInt8(min(max(c.x, 0), 1) * 255)
                    pixels[i + 1] = UInt8(min(max(c.y, 0), 1) * 255)
                    pixels[i + 2] = UInt8(min(max(c.z, 0), 1) * 255)
                }
            }
        }
        if let provider = CGDataProvider(data: Data(pixels) as CFData),
           let space = CGColorSpace(name: CGColorSpace.sRGB),
           let cgImage = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                 bytesPerRow: width * 4, space: space,
                                 bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                 provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) {
            image = UIImage(cgImage: cgImage)
        }
    }

    /// UV of `row` at `shade` (0 dark … 1 light), on texel centres.
    func uv(row: Int, shade: Float = 0.6) -> SIMD2<Float> {
        let r = min(max(row, 0), rowCount - 1)
        let s = min(max(shade, 0), 1)
        let u = (0.5 + s * Float(width - 1)) / Float(width)
        let v = (Float(r) + 0.5) / Float(rowCount)
        return SIMD2<Float>(u, v)
    }

    /// Linear-light colour the texture shows at `uv`.
    func linearColor(at uv: SIMD2<Float>) -> SIMD3<Float> {
        let row = min(max(Int(uv.y * Float(rowCount)), 0), rowCount - 1)
        let shade = min(max((uv.x * Float(width) - 0.5) / Float(max(width - 1, 1)), 0), 1)
        let c = PaletteAtlas.color(ramps[row], shade: shade)
        func linear(_ v: Float) -> Float { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return SIMD3<Float>(linear(c.x), linear(c.y), linear(c.z))
    }

    private static func color(_ ramp: Ramp, shade: Float) -> SIMD3<Float> {
        // Slight ease so the bright end isn't a flat band.
        let t = shade * shade * (3 - 2 * shade) * 0.5 + shade * 0.5
        return simd_mix(ramp.dark, ramp.light, SIMD3<Float>(repeating: t))
    }

    /// Point-sampled rows, linear along the ramp, no mips, clamped.
    func configure(_ property: SCNMaterialProperty) {
        property.contents = image
        property.wrapS = .clamp
        property.wrapT = .clamp
        property.minificationFilter = .linear
        property.magnificationFilter = .linear
        property.mipFilter = .none
        property.maxAnisotropy = 1
    }

    // MARK: - Registry (which materials are atlases)

    private static let lock = NSLock()
    private static var registry: [ObjectIdentifier: PaletteAtlas] = [:]
    private static var emissive: Set<ObjectIdentifier> = []
    /// Keeps registered materials alive so their identifiers stay unique.
    private static var retained: [SCNMaterial] = []

    /// `material`'s diffuse is this atlas. `glowing` materials stay their own
    /// element at far range (neon, lamps) instead of folding into vertex colours.
    static func register(_ atlas: PaletteAtlas, for material: SCNMaterial, glowing: Bool = false) {
        lock.withLock {
            registry[ObjectIdentifier(material)] = atlas
            if glowing { emissive.insert(ObjectIdentifier(material)) }
            retained.append(material)
        }
    }

    static func atlas(for material: SCNMaterial) -> PaletteAtlas? {
        lock.withLock { registry[ObjectIdentifier(material)] }
    }

    static func isGlowing(_ material: SCNMaterial) -> Bool {
        lock.withLock { emissive.contains(ObjectIdentifier(material)) }
    }
}

/// Emissive materials whose glow follows the time of day: building windows,
/// neon and street lamps are dim by day and come up through sunset.
/// `EnvironmentController` sets the level; LOD copies are registered too.
final class NightLights: @unchecked Sendable {
    static let shared = NightLights()

    private struct Entry {
        let material: SCNMaterial
        let day: CGFloat
        let night: CGFloat
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private var byMaterial: [ObjectIdentifier: (day: CGFloat, night: CGFloat)] = [:]
    private var level: Float = -1

    func register(_ material: SCNMaterial, day: Float, night: Float) {
        lock.withLock {
            entries.append(Entry(material: material, day: CGFloat(day), night: CGFloat(night)))
            byMaterial[ObjectIdentifier(material)] = (CGFloat(day), CGFloat(night))
            level = -1
        }
    }

    /// Registers `copy` with the same day / night levels as `source`, if it has any.
    func registerCopy(_ copy: SCNMaterial, of source: SCNMaterial) {
        lock.withLock {
            guard let levels = byMaterial[ObjectIdentifier(source)] else { return }
            entries.append(Entry(material: copy, day: levels.day, night: levels.night))
            byMaterial[ObjectIdentifier(copy)] = levels
            level = -1
        }
    }

    /// 0 = full daylight … 1 = night. Only touches materials when the level moves.
    func apply(darkness: Float) {
        lock.withLock {
            guard abs(darkness - level) > 0.01 else { return }
            level = darkness
            let t = CGFloat(min(max(darkness, 0), 1))
            for entry in entries {
                entry.material.emission.intensity = entry.day + (entry.night - entry.day) * t
            }
        }
    }
}
