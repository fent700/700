import Foundation
import Metal
import SceneKit
import UIKit
import simd

// MARK: - Geometry sets

/// The three detail levels for one geometry.
final class LODGeometrySet {
    enum Level: Int {
        case high, mid, far
    }

    let high: SCNGeometry
    let mid: SCNGeometry?
    /// nil with `hideWhenFar` = not drawn at all beyond the far distance.
    let far: SCNGeometry?
    let hideWhenFar: Bool

    init(high: SCNGeometry, mid: SCNGeometry?, far: SCNGeometry?, hideWhenFar: Bool) {
        self.high = high
        self.mid = mid
        self.far = far
        self.hideWhenFar = hideWhenFar
    }

    /// Geometry to draw at `level` (falls back to the next more detailed one).
    func geometry(at level: Level) -> SCNGeometry? {
        switch level {
        case .high: return high
        case .mid: return mid ?? high
        case .far: return hideWhenFar ? nil : (far ?? mid ?? high)
        }
    }

    var triangleCounts: (high: Int, mid: Int, far: Int) {
        func count(_ g: SCNGeometry?) -> Int { g?.elements.reduce(0) { $0 + $1.primitiveCount } ?? 0 }
        return (count(high), count(mid), count(far))
    }
}

// MARK: - Materials

/// Reduced-cost material variants, cached so every chunk shares the same instances
/// (shared materials keep SceneKit's state changes and draw calls down).
///
/// - mid (50–130 m): no clear coat, no AO map, normal map at half strength.
/// - lite / far (130 m+): no normal map, no clear coat, no AO, no shader
///   modifiers; roughness and metalness become constants.
/// - vertex-colour matte / glossy: one shared material each for far city chunks.
final class LODMaterials: @unchecked Sendable {
    private let lock = NSLock()
    private var midCache: [ObjectIdentifier: SCNMaterial] = [:]
    private var liteCache: [ObjectIdentifier: SCNMaterial] = [:]
    private var shadingCache: [ObjectIdentifier: TriangleSoup.FarShading] = [:]
    /// Keeps the source materials alive so their ObjectIdentifiers stay unique.
    private var retained: [SCNMaterial] = []

    let farMatte: SCNMaterial
    let farGlossy: SCNMaterial

    init() {
        farMatte = LODMaterials.vertexColorMaterial(roughness: 0.85, metalness: 0)
        farGlossy = LODMaterials.vertexColorMaterial(roughness: 0.3, metalness: 0.45)
    }

    func mid(for material: SCNMaterial) -> SCNMaterial {
        lock.withLock { () -> SCNMaterial in
            let key = ObjectIdentifier(material)
            if let cached = midCache[key] { return cached }
            guard let copy = material.copy() as? SCNMaterial else { return material }
            copy.name = (material.name ?? "material") + ".lodMid"
            copy.clearCoat.contents = nil
            copy.clearCoatRoughness.contents = nil
            copy.clearCoatNormal.contents = nil
            copy.ambientOcclusion.contents = nil
            copy.normal.intensity = material.normal.intensity * 0.5
            copy.shaderModifiers = material.shaderModifiers
            AsphaltSurfaceShader.copyArguments(from: material, to: copy)
            midCache[key] = copy
            retained.append(material)
            return copy
        }
    }

    func lite(for material: SCNMaterial) -> SCNMaterial {
        lock.withLock { () -> SCNMaterial in
            let key = ObjectIdentifier(material)
            if let cached = liteCache[key] { return cached }
            guard let copy = material.copy() as? SCNMaterial else { return material }
            copy.name = (material.name ?? "material") + ".lodFar"
            copy.normal.contents = nil
            copy.clearCoat.contents = nil
            copy.clearCoatRoughness.contents = nil
            copy.clearCoatNormal.contents = nil
            copy.ambientOcclusion.contents = nil
            copy.displacement.contents = nil
            copy.shaderModifiers = nil
            copy.roughness.contents = NSNumber(value: LODMaterials.scalar(material.roughness, default: 0.7))
            copy.metalness.contents = NSNumber(value: LODMaterials.scalar(material.metalness, default: 0))
            liteCache[key] = copy
            retained.append(material)
            return copy
        }
    }

    /// How `material` is folded into a far vertex-colour city chunk.
    func farShading(for material: SCNMaterial) -> TriangleSoup.FarShading {
        let key = ObjectIdentifier(material)
        if let cached = lock.withLock({ shadingCache[key] }) { return cached }

        let shading: TriangleSoup.FarShading
        let emission = material.emission.contents as? UIColor
        if let emission, LODMaterials.luminance(LODMaterials.linear(emission)) > 0.05,
           material.emission.intensity > 0.5 {
            shading = .own(lite(for: material))
        } else {
            let color = LODMaterials.averageLinearColor(of: material)
            let metal = LODMaterials.scalar(material.metalness, default: 0)
            let rough = LODMaterials.scalar(material.roughness, default: 0.7)
            shading = (metal > 0.3 || rough < 0.35) ? .glossy(color) : .matte(color)
        }
        lock.withLock {
            shadingCache[key] = shading
            retained.append(material)
        }
        return shading
    }

    // MARK: Helpers

    private static func vertexColorMaterial(roughness: Float, metalness: Float) -> SCNMaterial {
        let material = SCNMaterial()
        material.name = "lod.vertexColor"
        material.lightingModel = .physicallyBased
        material.diffuse.contents = UIColor.white      // multiplied by the vertex colour
        material.roughness.contents = NSNumber(value: roughness)
        material.metalness.contents = NSNumber(value: metalness)
        return material
    }

    /// A property's value as one number: NSNumber as-is, images averaged
    /// (honouring `textureComponents` for packed maps), colours by luminance.
    static func scalar(_ property: SCNMaterialProperty, default fallback: Float) -> Float {
        let contents = property.contents
        if let number = contents as? NSNumber { return number.floatValue * Float(property.intensity) }
        if let color = contents as? UIColor { return luminance(srgbComponents(color)) * Float(property.intensity) }
        if let average = averageSRGB(of: contents) {
            let channel: Float
            switch property.textureComponents {
            case .red: channel = average.x
            case .green: channel = average.y
            case .blue: channel = average.z
            default: channel = luminance(average)
            }
            return channel * Float(property.intensity)
        }
        return fallback
    }

    /// Average albedo (diffuse × multiply) in linear RGB, for vertex colours.
    static func averageLinearColor(of material: SCNMaterial) -> SIMD3<Float> {
        var base = SIMD3<Float>(repeating: 0.5)
        if let color = material.diffuse.contents as? UIColor {
            base = srgbComponents(color)
        } else if let average = averageSRGB(of: material.diffuse.contents) {
            base = average
        } else if let number = material.diffuse.contents as? NSNumber {
            base = SIMD3<Float>(repeating: number.floatValue)
        }
        var linear = toLinear(base) * Float(material.diffuse.intensity)
        if let tint = material.multiply.contents as? UIColor {
            linear *= toLinear(srgbComponents(tint))
        }
        return simd_clamp(linear, SIMD3<Float>(repeating: 0), SIMD3<Float>(repeating: 1))
    }

    static func linear(_ color: UIColor) -> SIMD3<Float> { toLinear(srgbComponents(color)) }

    static func luminance(_ c: SIMD3<Float>) -> Float { simd_dot(c, SIMD3<Float>(0.2126, 0.7152, 0.0722)) }

    private static func srgbComponents(_ color: UIColor) -> SIMD3<Float> {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        if !color.getRed(&r, green: &g, blue: &b, alpha: &a) {
            var white: CGFloat = 0
            color.getWhite(&white, alpha: &a)
            return SIMD3<Float>(repeating: Float(white))
        }
        return SIMD3<Float>(Float(r), Float(g), Float(b))
    }

    private static func toLinear(_ c: SIMD3<Float>) -> SIMD3<Float> {
        func channel(_ v: Float) -> Float { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return SIMD3<Float>(channel(c.x), channel(c.y), channel(c.z))
    }

    /// Mean sRGB colour of image `contents`: compressed textures report the average
    /// recorded at build time, UIImages are downsampled to 8×8. nil for anything else.
    private static func averageSRGB(of contents: Any?) -> SIMD3<Float>? {
        if let texture = contents as? MTLTexture {
            return CompressedTextures.average(of: texture)
        }
        guard let image = contents as? UIImage, let cgImage = image.cgImage,
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let side = 8
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                          bytesPerRow: side * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return nil }
        var sum = SIMD3<Float>(repeating: 0)
        for i in 0..<(side * side) {
            sum += SIMD3<Float>(Float(pixels[i * 4]), Float(pixels[i * 4 + 1]), Float(pixels[i * 4 + 2]))
        }
        return sum / Float(side * side * 255)
    }
}

// MARK: - Library (load time)

/// Pre-built LOD sets for reusable models (cars, hero palms), keyed by the
/// high-detail geometry. Clones share geometry with their prototype, so
/// anything cloned from a registered model finds its set at runtime.
final class LODLibrary: @unchecked Sendable {
    let materials: LODMaterials
    private let lock = NSLock()
    private var sets: [ObjectIdentifier: LODGeometrySet] = [:]

    init(materials: LODMaterials) {
        self.materials = materials
    }

    /// Builds sets for every readable geometry under `root`. Cell sizes are
    /// fractions of each geometry's bounding-box diagonal, so they work at any scale.
    /// - Returns: triangles at (high, mid, far) summed over the model.
    @discardableResult
    func register(model root: SCNNode, midCellFraction: Float, farCellFraction: Float,
                  hideWhenFar: Bool) -> (high: Int, mid: Int, far: Int) {
        var totals = (high: 0, mid: 0, far: 0)
        root.enumerateHierarchy { node, _ in
            guard let geometry = node.geometry, self.set(for: geometry) == nil,
                  node.skinner == nil, node.morpher == nil else { return }
            let soup = TriangleSoup()
            guard soup.append(geometry, transform: matrix_identity_float4x4), soup.triangleCount > 0 else { return }
            let diagonal = simd_length(soup.bounds().size)
            guard diagonal > 0 else { return }

            let midSoup = soup.simplified(cellSize: diagonal * midCellFraction)
            let mid = midSoup.makeGeometry(materialMap: { self.materials.mid(for: $0) })
            var far: SCNGeometry?
            if !hideWhenFar {
                let farSoup = soup.simplified(cellSize: diagonal * farCellFraction)
                far = farSoup.makeGeometry(materialMap: { self.materials.lite(for: $0) })
            }
            let lodSet = LODGeometrySet(high: geometry, mid: mid, far: far, hideWhenFar: hideWhenFar)
            self.lock.withLock { self.sets[ObjectIdentifier(geometry)] = lodSet }
            let counts = lodSet.triangleCounts
            totals.high += counts.high
            totals.mid += counts.mid
            totals.far += counts.far
        }
        return totals
    }

    func set(for geometry: SCNGeometry) -> LODGeometrySet? {
        lock.withLock { sets[ObjectIdentifier(geometry)] }
    }
}

/// Load-time LOD for one batched city chunk (world-space bounds; chunks don't move).
struct ChunkLOD {
    let node: SCNNode
    let set: LODGeometrySet
    let bounds: AxisBounds
}

// MARK: - Runtime switching

/// Checks the camera distance to every registered entity each frame and swaps
/// its meshes between high / mid / far detail at `lodMidDistance` and
/// `lodFarDistance`, with `lodHysteresis` metres of dead band so nothing
/// flickers at a threshold. Static entities measure to the nearest point of
/// their bounds (a chunk you stand in is always high detail); moving ones
/// measure to their node minus a radius.
///
/// Runs on SceneKit's render thread (`GameLoop.didSimulatePhysics`).
final class LODSystem {
    private final class Entity {
        let bindings: [(node: SCNNode, set: LODGeometrySet)]
        let bounds: AxisBounds?
        weak var anchor: SCNNode?
        let radius: Float
        /// Most detailed level this entity may use (AI traffic is capped at `.mid`).
        let minimumLevel: LODGeometrySet.Level
        var level: LODGeometrySet.Level = .high
        var applied = false
        var culled = false

        init(bindings: [(node: SCNNode, set: LODGeometrySet)], bounds: AxisBounds?, anchor: SCNNode?, radius: Float,
             minimumLevel: LODGeometrySet.Level) {
            self.bindings = bindings
            self.bounds = bounds
            self.anchor = anchor
            self.radius = radius
            self.minimumLevel = minimumLevel
        }
    }

    private let baseMidDistance: Float
    private let baseFarDistance: Float
    private var midDistance: Float
    private var farDistance: Float
    private let hysteresis: Float
    /// Static chunks entirely beyond this are hidden (they'd be pure fog colour anyway).
    private let cullDistance: Float
    private var entities: [Entity] = []

    /// Entities currently at each level, and static chunks culled by distance (for the HUD).
    private(set) var counts = (high: 0, mid: 0, far: 0, culled: 0)

    init(settings: RenderSettings) {
        baseMidDistance = settings.lodMidDistance
        baseFarDistance = settings.lodFarDistance
        midDistance = settings.lodMidDistance
        farDistance = settings.lodFarDistance
        hysteresis = settings.lodHysteresis
        cullDistance = settings.fogEnd + 20
    }

    /// Pulls both switch distances in (scale < 1) when the device is hot or low on memory.
    func setDistanceScale(_ scale: Float) {
        midDistance = baseMidDistance * scale
        farDistance = baseFarDistance * scale
    }

    var entityCount: Int { entities.count }

    func registerStatic(_ chunk: ChunkLOD) {
        entities.append(Entity(bindings: [(chunk.node, chunk.set)], bounds: chunk.bounds, anchor: nil, radius: 0,
                               minimumLevel: .high))
    }

    /// Registers every node under `root` whose geometry has a set in `library`.
    /// `anchor` (default `root`) is the node whose position is measured.
    func registerDynamic(_ root: SCNNode, library: LODLibrary, anchor: SCNNode? = nil, radius: Float,
                         minimumLevel: LODGeometrySet.Level = .high) {
        var bindings: [(node: SCNNode, set: LODGeometrySet)] = []
        root.enumerateHierarchy { node, _ in
            if let geometry = node.geometry, let set = library.set(for: geometry) {
                bindings.append((node, set))
            }
        }
        guard !bindings.isEmpty else { return }
        entities.append(Entity(bindings: bindings, bounds: nil, anchor: anchor ?? root, radius: radius,
                               minimumLevel: minimumLevel))
    }

    func update(cameraPosition camera: SIMD3<Float>) {
        var high = 0, mid = 0, far = 0, culled = 0
        for entity in entities {
            let distance: Float
            if let bounds = entity.bounds {
                let nearest = simd_clamp(camera, bounds.min, bounds.max)
                distance = simd_distance(camera, nearest)
                // Distance culling for static chunks (SceneKit already frustum-culls).
                let isCulled = distance > cullDistance
                if isCulled != entity.culled {
                    entity.culled = isCulled
                    entity.applied = false
                    if isCulled {
                        for binding in entity.bindings { binding.node.isHidden = true }
                    }
                }
                if isCulled {
                    culled += 1
                    continue
                }
            } else if let anchor = entity.anchor {
                distance = max(simd_distance(camera, anchor.presentation.simdWorldPosition) - entity.radius, 0)
            } else {
                continue
            }

            let level = nextLevel(from: entity.level, distance: distance)
            if level != entity.level || !entity.applied {
                entity.level = level
                entity.applied = true
                let drawn = level.rawValue < entity.minimumLevel.rawValue ? entity.minimumLevel : level
                for binding in entity.bindings {
                    let geometry = binding.set.geometry(at: drawn)
                    binding.node.isHidden = geometry == nil
                    if let geometry { binding.node.geometry = geometry }
                }
            }
            switch level {
            case .high: high += 1
            case .mid: mid += 1
            case .far: far += 1
            }
        }
        counts = (high, mid, far, culled)
    }

    private func nextLevel(from current: LODGeometrySet.Level, distance d: Float) -> LODGeometrySet.Level {
        switch current {
        case .high:
            if d > farDistance + hysteresis { return .far }
            if d > midDistance + hysteresis { return .mid }
            return .high
        case .mid:
            if d < midDistance - hysteresis { return .high }
            if d > farDistance + hysteresis { return .far }
            return .mid
        case .far:
            if d < midDistance - hysteresis { return .high }
            if d < farDistance - hysteresis { return .mid }
            return .far
        }
    }
}
