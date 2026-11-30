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

    /// Draw calls (geometry elements) at each level, for the HUD's live count.
    let elementCounts: (high: Int, mid: Int, far: Int)

    init(high: SCNGeometry, mid: SCNGeometry?, far: SCNGeometry?, hideWhenFar: Bool) {
        self.high = high
        self.mid = mid
        self.far = far
        self.hideWhenFar = hideWhenFar
        let midCount = (mid ?? high).elements.count
        elementCounts = (high.elements.count, midCount, hideWhenFar ? 0 : (far?.elements.count ?? midCount))
    }

    func drawCalls(at level: Level) -> Int {
        switch level {
        case .high: return elementCounts.high
        case .mid: return elementCounts.mid
        case .far: return elementCounts.far
        }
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
            FoliageShader.copyArguments(from: material, to: copy)
            if material.shaderModifiers?[.fragment] == VehicleShaders.glass,
               let opacity = material.value(forKey: VehicleShaders.glassOpacityKey) {
                copy.setValue(opacity, forKey: VehicleShaders.glassOpacityKey)
            }
            NightLights.shared.registerCopy(copy, of: material)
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
            if material.shaderModifiers?[.fragment] == VehicleShaders.glass {
                // Far glass: opaque dark tint, no Fresnel pass.
                copy.writesToDepthBuffer = true
                copy.blendMode = .replace
            }
            copy.shaderModifiers = nil
            copy.roughness.contents = NSNumber(value: LODMaterials.scalar(material.roughness, default: 0.7))
            copy.metalness.contents = NSNumber(value: LODMaterials.scalar(material.metalness, default: 0))
            NightLights.shared.registerCopy(copy, of: material)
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
        if PaletteAtlas.isGlowing(material) {
            shading = .own(lite(for: material))           // neon / lamps keep their glow (UVs are kept)
        } else if let atlas = PaletteAtlas.atlas(for: material) {
            let rough = LODMaterials.scalar(material.roughness, default: 0.7)
            shading = .atlas(atlas, glossy: rough < 0.35)  // per-vertex colour sampled from the atlas
        } else if let emission, LODMaterials.luminance(LODMaterials.linear(emission)) > 0.05,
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

/// Load-time LOD for one city chunk (world-space bounds; chunks don't move).
/// `root` is hidden when the chunk is culled; each binding switches level.
struct ChunkLOD {
    let root: SCNNode
    let bindings: [(node: SCNNode, set: LODGeometrySet)]
    let bounds: AxisBounds
}

// MARK: - View frustum

/// The camera's four side planes in world space, for CPU culling. Built from
/// SceneKit's own projection for the current viewport, so it matches what is
/// drawn whichever way the field of view is measured. Near / far are left to
/// the distance cull. Planes face inward: dot(n, p) + d ≥ 0 inside.
struct ViewFrustum {
    private var left = SIMD4<Float>(repeating: 0)
    private var right = SIMD4<Float>(repeating: 0)
    private var bottom = SIMD4<Float>(repeating: 0)
    private var top = SIMD4<Float>(repeating: 0)
    let position: SIMD3<Float>

    init?(camera node: SCNNode, viewport: CGSize) {
        guard let camera = node.camera else { return nil }
        let size = viewport.width > 1 && viewport.height > 1 ? viewport : CGSize(width: 2098, height: 965)
        let projection = simd_float4x4(camera.projectionTransform(withViewportSize: size))
        let view = simd_inverse(node.simdWorldTransform)
        let m = projection * view
        // Rows of the combined matrix (simd matrices are column-major).
        let r0 = SIMD4<Float>(m.columns.0.x, m.columns.1.x, m.columns.2.x, m.columns.3.x)
        let r1 = SIMD4<Float>(m.columns.0.y, m.columns.1.y, m.columns.2.y, m.columns.3.y)
        let r3 = SIMD4<Float>(m.columns.0.w, m.columns.1.w, m.columns.2.w, m.columns.3.w)
        func normalized(_ p: SIMD4<Float>) -> SIMD4<Float> {
            let length = simd_length(SIMD3<Float>(p.x, p.y, p.z))
            return length > 1e-6 ? p / length : p
        }
        left = normalized(r3 + r0)
        right = normalized(r3 - r0)
        bottom = normalized(r3 + r1)
        top = normalized(r3 - r1)
        position = node.simdWorldPosition
    }

    /// The box (grown by `margin`) is at least partly inside all four side planes.
    func intersects(min lower: SIMD3<Float>, max upper: SIMD3<Float>, margin: Float = 0) -> Bool {
        let lo = lower - margin, hi = upper + margin
        func outside(_ plane: SIMD4<Float>) -> Bool {
            // The box corner furthest along the plane normal.
            let p = SIMD3<Float>(plane.x >= 0 ? hi.x : lo.x, plane.y >= 0 ? hi.y : lo.y, plane.z >= 0 ? hi.z : lo.z)
            return simd_dot(SIMD3<Float>(plane.x, plane.y, plane.z), p) + plane.w < 0
        }
        return !(outside(left) || outside(right) || outside(bottom) || outside(top))
    }

    func intersects(center: SIMD3<Float>, radius: Float) -> Bool {
        func outside(_ plane: SIMD4<Float>) -> Bool {
            simd_dot(SIMD3<Float>(plane.x, plane.y, plane.z), center) + plane.w < -radius
        }
        return !(outside(left) || outside(right) || outside(bottom) || outside(top))
    }
}

// MARK: - Runtime switching

/// Checks every registered entity each frame: culls what can't be seen, and
/// swaps the rest between high / mid / far meshes at `lodMidDistance` and
/// `lodFarDistance`, with `lodHysteresis` metres of dead band so nothing
/// flickers at a threshold. Static entities measure to the nearest point of
/// their bounds (a chunk you stand in is always high detail); moving ones
/// measure to their node minus a radius.
///
/// Culling (HUD `C`):
/// - distance: static chunks entirely beyond the fog end are hidden (pure fog colour)
/// - frustum: chunks and dynamic entities outside the view are hidden, unless
///   their shadow could still fall into view: the box is also tested swept
///   along the sun / moon direction (`shadowReach`), so an off-screen tower
///   still casts across the street you're looking at
///
/// Runs on SceneKit's render thread (`GameLoop.didSimulatePhysics`).
final class LODSystem {
    private final class Entity {
        let bindings: [(node: SCNNode, set: LODGeometrySet)]
        let bounds: AxisBounds?
        /// Hidden as a whole when a static chunk is culled.
        let root: SCNNode?
        weak var anchor: SCNNode?
        let radius: Float
        /// Most detailed level this entity may use (AI traffic is capped at `.mid`).
        let minimumLevel: LODGeometrySet.Level
        var level: LODGeometrySet.Level = .high
        var applied = false
        var culled = false

        init(bindings: [(node: SCNNode, set: LODGeometrySet)], bounds: AxisBounds?, root: SCNNode?, anchor: SCNNode?,
             radius: Float, minimumLevel: LODGeometrySet.Level) {
            self.bindings = bindings
            self.bounds = bounds
            self.root = root
            self.anchor = anchor
            self.radius = radius
            self.minimumLevel = minimumLevel
        }
    }

    struct Counts {
        var high = 0
        var mid = 0
        var far = 0
        /// Static chunks and dynamic entities hidden by distance or frustum culling.
        var culled = 0
        /// Draw calls submitted for visible LOD entities this frame (main pass).
        var drawCalls = 0
    }

    private let baseMidDistance: Float
    private let baseFarDistance: Float
    private var midDistance: Float
    private var farDistance: Float
    private let hysteresis: Float
    /// Static chunks entirely beyond this are hidden (they'd be pure fog colour anyway).
    private let cullDistance: Float
    /// How far a shadow can stretch toward the view from an off-screen caster.
    private let shadowReach: Float
    private var shadowDistance: Float
    private var entities: [Entity] = []

    /// Entities at each level, culled entities and visible draw calls (for the HUD).
    private(set) var counts = Counts()

    init(settings: RenderSettings) {
        baseMidDistance = settings.lodMidDistance
        baseFarDistance = settings.lodFarDistance
        midDistance = settings.lodMidDistance
        farDistance = settings.lodFarDistance
        hysteresis = settings.lodHysteresis
        cullDistance = settings.cullDistance
        shadowReach = settings.shadowCasterReach
        shadowDistance = settings.maxShadowDistance
    }

    /// Pulls both switch distances in (scale < 1) when the device is hot or low on memory.
    func setDistanceScale(_ scale: Float) {
        midDistance = baseMidDistance * scale
        farDistance = baseFarDistance * scale
    }

    /// The governor's shadow distance (casters beyond it plus `shadowReach` can't matter).
    func setShadowDistance(_ distance: Float) {
        shadowDistance = distance
    }

    var entityCount: Int { entities.count }

    func registerStatic(_ chunk: ChunkLOD) {
        entities.append(Entity(bindings: chunk.bindings, bounds: chunk.bounds, root: chunk.root, anchor: nil,
                               radius: 0, minimumLevel: .high))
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
        entities.append(Entity(bindings: bindings, bounds: nil, root: nil, anchor: anchor ?? root, radius: radius,
                               minimumLevel: minimumLevel))
    }

    /// - Parameters:
    ///   - frustum: the camera's view; nil disables frustum culling (distance only)
    ///   - lightTravel: direction the sun / moon light travels (shadows fall that way)
    func update(cameraPosition camera: SIMD3<Float>, frustum: ViewFrustum?, lightTravel: SIMD3<Float>) {
        var result = Counts()
        var sweep = SIMD3<Float>(lightTravel.x, 0, lightTravel.z)
        let sweepLength = simd_length(sweep)
        sweep = sweepLength > 1e-3 ? sweep / sweepLength : .zero
        // How far a shadow runs per metre of height: 1 / tan(elevation). At a low
        // golden-hour sun a 40 m block's shadow is 150 m+, so a fixed reach let
        // off-screen buildings and palms be culled with their shadows still in
        // view, and shadows blinked out as you looked around.
        let travel = simd_length(lightTravel) > 1e-3 ? simd_normalize(lightTravel) : SIMD3<Float>(0, -1, 0)
        let sinElevation = max(-travel.y, 0.05)
        let shadowPerMetre = min(sqrt(max(1 - sinElevation * sinElevation, 0)) / sinElevation, 8)
        let maxSweep = shadowDistance + 20
        let casterRange = shadowDistance + min(shadowReach + 60 * shadowPerMetre, 260)

        for entity in entities {
            let distance: Float
            var visible = true
            if let bounds = entity.bounds {
                let nearest = simd_clamp(camera, bounds.min, bounds.max)
                distance = simd_distance(camera, nearest)
                if distance > cullDistance {
                    visible = false
                } else if let frustum, !frustum.intersects(min: bounds.min, max: bounds.max, margin: 2) {
                    // Off screen: keep it only if its shadow can reach into view.
                    visible = false
                    if distance < casterRange {
                        let height = max(bounds.max.y, 1)
                        let reach = min(max(shadowReach, height * shadowPerMetre), maxSweep)
                        let offset = sweep * reach
                        let swept = (simd_min(bounds.min, bounds.min + offset), simd_max(bounds.max, bounds.max + offset))
                        visible = frustum.intersects(min: swept.0, max: swept.1, margin: 2)
                    }
                }
            } else if let anchor = entity.anchor {
                // Parked (hidden) pool entries cost nothing and aren't counted.
                if anchor.isHidden { continue }
                let position = anchor.presentation.simdWorldPosition
                distance = max(simd_distance(camera, position) - entity.radius, 0)
                if let frustum, distance > 12 {
                    let reach = entity.radius + 1.5
                    // Palms and trees are ~3–4 radii tall: test spheres along the shadow.
                    let shadowLength = min(entity.radius * 3.5 * shadowPerMetre, maxSweep)
                    visible = frustum.intersects(center: position, radius: reach)
                    if !visible, distance < shadowDistance + shadowLength {
                        var along: Float = 6
                        while along <= shadowLength + 0.1, !visible {
                            visible = frustum.intersects(center: position + sweep * along, radius: reach + 4)
                            along += 8
                        }
                    }
                }
            } else {
                continue
            }

            if !visible {
                result.culled += 1
                if !entity.culled {
                    entity.culled = true
                    entity.applied = false
                    if let root = entity.root {
                        root.isHidden = true
                    } else {
                        for binding in entity.bindings { binding.node.isHidden = true }
                    }
                }
                continue
            }
            if entity.culled {
                entity.culled = false
                entity.applied = false
                entity.root?.isHidden = false
            }

            let level = nextLevel(from: entity.level, distance: distance)
            let drawn = level.rawValue < entity.minimumLevel.rawValue ? entity.minimumLevel : level
            if level != entity.level || !entity.applied {
                entity.level = level
                entity.applied = true
                for binding in entity.bindings {
                    let geometry = binding.set.geometry(at: drawn)
                    binding.node.isHidden = geometry == nil
                    if let geometry { binding.node.geometry = geometry }
                }
            }
            for binding in entity.bindings { result.drawCalls += binding.set.drawCalls(at: drawn) }
            switch level {
            case .high: result.high += 1
            case .mid: result.mid += 1
            case .far: result.far += 1
            }
        }
        counts = result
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
