import Foundation
import SceneKit
import UIKit
import simd

/// A building piece cut from a city kit: base at y = 0, centred on x/z, unscaled.
struct KitPrototype {
    let geometry: SCNGeometry
    let size: SIMD3<Float>
}

/// Static content and colliders for one square chunk of the world before batching.
private final class CityChunk {
    let content = SCNNode()
    let builder = MeshBuilder()
    var shapes: [SCNPhysicsShape] = []
    var transforms: [NSValue] = []

    func addCollider(size: SIMD3<Float>, center: SIMD3<Float>, yaw: Float = 0) {
        guard size.x > 0.01, size.y > 0.01, size.z > 0.01 else { return }
        let box = SCNBox(width: CGFloat(size.x), height: CGFloat(size.y), length: CGFloat(size.z), chamferRadius: 0)
        shapes.append(SCNPhysicsShape(geometry: box, options: nil))
        var matrix = Transform3D.rotationY(yaw)
        matrix.columns.3 = SIMD4<Float>(center.x, center.y, center.z, 1)
        transforms.append(NSValue(scnMatrix4: SCNMatrix4(matrix)))
    }
}

private struct ChunkKey: Hashable {
    let x: Int
    let z: Int
}

/// Lays out the whole playable city and batches it into chunks.
///
/// Zones (blocks are `blockSize` squares separated by `roadWidth` roads):
/// - centre block: plaza with fountain, hero palms, benches (player spawn)
/// - ring 1: one landmark per block (Build_A_City pieces)
/// - ring 2: downtown, 2×2 lots of tall kit buildings and generated towers
/// - ring 3+: pastel art-deco low-rise in 3×3 lots, with four palm parks
/// - every block: sidewalks, street palms, shrubs, street lamps
/// - roads: dashed centre lines and zebra crossings
/// - east: Ocean Drive, boardwalk, beach, umbrellas, lifeguard towers, ocean
/// - west: industrial yard with container stacks and warehouses
/// - north/south: palm boulevards and parking lots
final class CityGridBuilder {
    private let spec: CityAssetSpec
    private let palette: MaterialPalette
    private let landmarks: [KitPrototype]
    private let tallBuildings: [KitPrototype]
    private let lowBuildings: [KitPrototype]
    private let heroPalm: SCNNode?
    /// When set, every chunk also gets mid / far LOD meshes (see LODSystem).
    private let lodMaterials: LODMaterials?

    private var rng: SeededGenerator
    private var chunks: [ChunkKey: CityChunk] = [:]
    private var chunkOrder: [ChunkKey] = []
    private var heroNodes: [SCNNode] = []
    private var landmarkCursor = 0

    private let half = GameConfig.worldSize / 2
    private var pitch: Float { spec.blockSize + spec.roadWidth }
    private var curb: Float { spec.sidewalkHeight }
    /// Outer edge of the outermost blocks.
    private var cityEdge: Float { Float(spec.gridRadius) * pitch + spec.blockSize / 2 }
    /// Centre lines of every road, including the perimeter roads.
    private var roadLines: [Float] {
        var lines: [Float] = []
        for k in -spec.gridRadius...spec.gridRadius - 1 { lines.append((Float(k) + 0.5) * pitch) }
        lines.append(-(cityEdge + spec.roadWidth / 2))
        lines.append(cityEdge + spec.roadWidth / 2)
        return lines.sorted()
    }
    /// x where the beach starts (east side of Ocean Drive).
    private var beachStart: Float { cityEdge + spec.roadWidth }
    private let shoreX: Float = 190

    init(spec: CityAssetSpec, palette: MaterialPalette, landmarks: [KitPrototype],
         buildings: [KitPrototype], heroPalm: SCNNode?, lodMaterials: LODMaterials? = nil) {
        self.spec = spec
        self.lodMaterials = lodMaterials
        self.palette = palette
        self.landmarks = landmarks
        self.heroPalm = heroPalm
        let slender = buildings.filter { $0.size.y / max($0.size.x, $0.size.z, 0.01) > 1.1 }
        let stocky = buildings.filter { $0.size.y / max($0.size.x, $0.size.z, 0.01) <= 1.1 }
        tallBuildings = slender.isEmpty ? buildings : slender
        lowBuildings = stocky.isEmpty ? buildings : stocky
        rng = SeededGenerator(seed: spec.seed)
    }

    // MARK: - Build

    func build() -> CityAsset {
        layGround()
        for blockX in -spec.gridRadius...spec.gridRadius {
            for blockZ in -spec.gridRadius...spec.gridRadius {
                buildBlock(blockX, blockZ)
            }
        }
        paintRoads()
        if spec.beach { buildBeach() }
        if spec.industrialYard { buildIndustrialYard() }
        buildOuterBoulevards()
        return finish()
    }

    // MARK: - Chunks

    private func chunk(at p: SIMD3<Float>) -> CityChunk {
        let size = max(spec.chunkSize, 20)
        let key = ChunkKey(x: Int(((p.x + half) / size).rounded(.down)),
                           z: Int(((p.z + half) / size).rounded(.down)))
        if let existing = chunks[key] { return existing }
        let chunk = CityChunk()
        chunks[key] = chunk
        chunkOrder.append(key)
        return chunk
    }

    private func finish() -> CityAsset {
        var nodes: [SCNNode] = []
        var colliders: [SCNNode] = []
        var drawCalls = 0
        var triangles = 0
        var lods: [ChunkLOD] = []
        let render = RenderSettings.current
        for key in chunkOrder {
            guard let chunk = chunks[key] else { continue }
            let name = "CityChunk_\(key.x)_\(key.z)"
            if let procedural = chunk.builder.makeNode(name: "\(name).procedural") {
                chunk.content.addChildNode(procedural)
            }
            let batched = StaticBatcher.batch(chunk.content, name: name)
            nodes.append(batched.node)
            drawCalls += batched.drawCalls
            triangles += batched.triangles

            if let lodMaterials, let geometryNode = batched.geometryNode, let high = geometryNode.geometry {
                // Mid: ~35 cm clusters with lighter materials. Far: ~1.6 m clusters,
                // texture-free vertex colours (no normal / clear-coat / roughness sampling).
                let mid = batched.soup.simplified(cellSize: render.cityMidCell)
                    .makeGeometry(materialMap: { lodMaterials.mid(for: $0) })
                let far = batched.soup.simplified(cellSize: render.cityFarCell)
                    .makeVertexColorGeometry(matte: lodMaterials.farMatte, glossy: lodMaterials.farGlossy,
                                             shading: { lodMaterials.farShading(for: $0) })
                let set = LODGeometrySet(high: high, mid: mid, far: far, hideWhenFar: false)
                lods.append(ChunkLOD(node: geometryNode, set: set, bounds: batched.soup.bounds()))
            }

            guard !chunk.shapes.isEmpty else { continue }
            let body = SCNPhysicsBody(type: .static,
                                      shape: SCNPhysicsShape(shapes: chunk.shapes, transforms: chunk.transforms))
            body.friction = 0.6
            body.restitution = 0.1
            body.categoryBitMask = PhysicsCategory.world
            body.collisionBitMask = PhysicsCategory.all
            let collider = SCNNode()
            collider.name = "\(name).collider"
            collider.physicsBody = body
            colliders.append(collider)
        }
        return CityAsset(chunks: nodes, colliders: colliders, heroNodes: heroNodes, ocean: makeOcean(),
                         water: palette.water, drawCallEstimate: drawCalls + heroNodes.count * 3,
                         triangleCount: triangles, chunkLODs: lods, roads: makeRoadNetwork())
    }

    // MARK: - Ground & roads

    private func layGround() {
        let tile: Float = 40
        var x = -half
        while x < beachStart - 0.01 {
            let x1 = min(x + tile, beachStart)
            var z = -half
            while z < half - 0.01 {
                let z1 = min(z + tile, half)
                let center = SIMD3<Float>((x + x1) / 2, 0, (z + z1) / 2)
                chunk(at: center).builder.addFlatRect(center: center, width: x1 - x, length: z1 - z,
                                                      material: palette.asphalt)
                z = z1
            }
            x = x1
        }
    }

    private func paintRoads() {
        let lines = roadLines
        let reach = cityEdge + spec.roadWidth
        let halfRoad = spec.roadWidth / 2
        let y: Float = 0.015

        func nearCrossing(_ value: Float) -> Bool {
            lines.contains { abs($0 - value) < halfRoad + 3.2 }
        }

        for line in lines {
            // Dashed yellow centre line, both directions of the grid.
            var t = -reach
            while t < reach {
                let mid = t + 1.5
                if !nearCrossing(mid) {
                    let alongZ = SIMD3<Float>(line, y, mid)
                    chunk(at: alongZ).builder.addFlatRect(center: alongZ, width: 0.18, length: 3,
                                                          material: palette.paintYellow)
                    let alongX = SIMD3<Float>(mid, y, line)
                    chunk(at: alongX).builder.addFlatRect(center: alongX, width: 3, length: 0.18,
                                                          material: palette.paintYellow)
                }
                t += 6
            }
        }

        // Zebra crossings on every approach to every intersection.
        for lx in lines {
            for lz in lines {
                for direction: Float in [-1, 1] {
                    let offset = halfRoad + 1.6
                    for stripe in 0..<9 {
                        let across = -halfRoad + 0.6 + Float(stripe) * ((spec.roadWidth - 1.2) / 8)
                        // Road running along z (at x = lx), crossing just north/south of the junction.
                        let a = SIMD3<Float>(lx + across, y, lz + direction * offset)
                        chunk(at: a).builder.addFlatRect(center: a, width: 0.5, length: 2.4, material: palette.paintWhite)
                        // Road running along x (at z = lz).
                        let b = SIMD3<Float>(lx + direction * offset, y, lz + across)
                        chunk(at: b).builder.addFlatRect(center: b, width: 2.4, length: 0.5, material: palette.paintWhite)
                    }
                }
            }
        }
    }

    // MARK: - Blocks

    private func buildBlock(_ blockX: Int, _ blockZ: Int) {
        let center = SIMD3<Float>(Float(blockX) * pitch, 0, Float(blockZ) * pitch)
        let ring = max(abs(blockX), abs(blockZ))

        if ring == 0 {
            buildPlaza(center)
            return
        }
        let isPark = ring == spec.gridRadius && (blockX == 0 || blockZ == 0)
        let chunk = self.chunk(at: center)

        // Raised sidewalk / park slab.
        chunk.builder.addBox(base: center, size: SIMD3<Float>(spec.blockSize, curb, spec.blockSize),
                             side: palette.sidewalk, top: isPark ? palette.grass : palette.sidewalk)
        chunk.addCollider(size: SIMD3<Float>(spec.blockSize, curb, spec.blockSize),
                          center: center + SIMD3<Float>(0, curb / 2, 0))

        if isPark {
            buildPark(center)
        } else if ring == 1, landmarkCursor < landmarks.count {
            placeLandmark(landmarks[landmarkCursor], in: center, footprint: spec.blockSize - 2 * spec.sidewalkWidth)
            landmarkCursor += 1
        } else {
            let downtown = ring <= 2
            fillLots(center: center, perSide: downtown ? 2 : 3, downtown: downtown)
        }
        dressStreetEdges(center, lush: !isPark && ring >= 3)
    }

    private func fillLots(center: SIMD3<Float>, perSide: Int, downtown: Bool) {
        let inner = spec.blockSize - 2 * spec.sidewalkWidth
        let lot = inner / Float(perSide)
        for i in 0..<perSide {
            for j in 0..<perSide {
                let offset = SIMD3<Float>(-inner / 2 + lot * (Float(i) + 0.5), curb, -inner / 2 + lot * (Float(j) + 0.5))
                let position = center + offset
                // Face the nearest street.
                let yaw: Float = abs(offset.x) > abs(offset.z)
                    ? (offset.x > 0 ? Float.pi / 2 : -Float.pi / 2)
                    : (offset.z > 0 ? 0 : Float.pi)
                let footprint = lot * 0.88

                if downtown, landmarkCursor < landmarks.count, i == 0, j == 0 {
                    placeLandmark(landmarks[landmarkCursor], in: position, footprint: lot * 0.92)
                    landmarkCursor += 1
                    continue
                }

                let roll = Float.random(in: 0...1, using: &rng)
                if downtown {
                    if roll < 0.45, !tallBuildings.isEmpty {
                        placeKitBuilding(pick(tallBuildings), at: position, yaw: yaw, footprint: footprint, maxHeight: 80)
                    } else if roll < 0.8 {
                        addGlassTower(at: position, footprint: footprint, yaw: yaw)
                    } else {
                        addDecoBuilding(at: position, footprint: footprint, yaw: yaw,
                                        floors: Int.random(in: 7...14, using: &rng))
                    }
                } else {
                    if roll < 0.4, !lowBuildings.isEmpty {
                        placeKitBuilding(pick(lowBuildings), at: position, yaw: yaw, footprint: footprint, maxHeight: 24)
                    } else {
                        addDecoBuilding(at: position, footprint: footprint, yaw: yaw,
                                        floors: Int.random(in: 2...5, using: &rng))
                    }
                }
            }
        }
    }

    private func pick(_ list: [KitPrototype]) -> KitPrototype {
        list[Int.random(in: 0..<list.count, using: &rng)]
    }

    // MARK: - Kit buildings

    private func placeLandmark(_ prototype: KitPrototype, in position: SIMD3<Float>, footprint: Float) {
        var base = position
        base.y = curb
        let finish = palette.landmarkFinishes[Int.random(in: 0..<palette.landmarkFinishes.count, using: &rng)]
        place(prototype, at: base, yaw: Float(Int.random(in: 0..<4, using: &rng)) * Float.pi / 2,
              footprint: footprint, maxHeight: 85, finish: finish)
    }

    private func placeKitBuilding(_ prototype: KitPrototype, at position: SIMD3<Float>, yaw: Float,
                                  footprint: Float, maxHeight: Float) {
        let finish = palette.facades[Int.random(in: 0..<palette.facades.count, using: &rng)]
        place(prototype, at: position, yaw: yaw, footprint: footprint, maxHeight: maxHeight, finish: finish)
        // Some kit buildings get a neon rooftop sign.
        if Float.random(in: 0...1, using: &rng) < 0.25 {
            let scale = fitScale(prototype, footprint: footprint, maxHeight: maxHeight)
            let top = prototype.size.y * scale
            let width = min(prototype.size.x, prototype.size.z) * scale * 0.6
            let sign = position + rotate(SIMD3<Float>(0, top, 0), yaw)
            chunk(at: position).builder.addBox(base: sign, size: SIMD3<Float>(width, 1.2, 0.25), yaw: yaw,
                                               side: randomNeon())
        }
    }

    private func fitScale(_ prototype: KitPrototype, footprint: Float, maxHeight: Float) -> Float {
        var scale = footprint / max(prototype.size.x, prototype.size.z, 0.01)
        if prototype.size.y * scale > maxHeight { scale = maxHeight / max(prototype.size.y, 0.01) }
        return scale
    }

    private func place(_ prototype: KitPrototype, at position: SIMD3<Float>, yaw: Float, footprint: Float,
                       maxHeight: Float, finish: SCNMaterial) {
        guard let geometry = prototype.geometry.copy() as? SCNGeometry else { return }
        geometry.name = TriangleSoup.boxUVTag
        let glass = palette.glassFacades[Int.random(in: 0..<palette.glassFacades.count, using: &rng)]
        geometry.materials = prototype.geometry.materials.map { original -> SCNMaterial in
            let name = (original.name ?? "").lowercased()
            if name.contains("roof") { return palette.roof }
            if name.contains("ice") || name.contains("glass") || name.contains("window") { return glass }
            return finish
        }
        let scale = fitScale(prototype, footprint: footprint, maxHeight: maxHeight)
        let node = SCNNode(geometry: geometry)
        node.simdTransform = Transform3D.place(position: position, yaw: yaw, scale: scale)
        let chunk = self.chunk(at: position)
        chunk.content.addChildNode(node)
        let size = prototype.size * scale
        chunk.addCollider(size: size, center: position + SIMD3<Float>(0, size.y / 2, 0), yaw: yaw)
    }

    // MARK: - Generated buildings

    /// Miami-deco block: pastel stucco, white cornices, stepped crown, neon trim, rooftop clutter.
    private func addDecoBuilding(at base: SIMD3<Float>, footprint: Float, yaw: Float, floors: Int) {
        let builder = chunk(at: base).builder
        let facade = palette.facades[Int.random(in: 0..<palette.facades.count, using: &rng)]
        let w = footprint * Float.random(in: 0.8...1, using: &rng)
        let d = footprint * Float.random(in: 0.8...1, using: &rng)
        let floorHeight: Float = 3.2
        let bodyHeight = Float(floors) * floorHeight

        builder.addBox(base: base, size: SIMD3<Float>(w, bodyHeight, d), yaw: yaw, side: facade, top: palette.roof)
        // Cornice bands every three floors plus a deeper parapet cornice.
        var level = 3
        while level < floors {
            builder.addBox(base: base + SIMD3<Float>(0, Float(level) * floorHeight - 0.15, 0),
                           size: SIMD3<Float>(w + 0.3, 0.3, d + 0.3), yaw: yaw, side: palette.trim)
            level += 3
        }
        builder.addBox(base: base + SIMD3<Float>(0, bodyHeight, 0), size: SIMD3<Float>(w + 0.5, 0.6, d + 0.5),
                       yaw: yaw, side: palette.trim)
        var top = bodyHeight + 0.6

        if floors >= 6 {
            // Stepped art-deco crown with a spire.
            let setback = SIMD3<Float>(w * 0.68, 2 * floorHeight, d * 0.68)
            builder.addBox(base: base + SIMD3<Float>(0, top, 0), size: setback, yaw: yaw, side: facade, top: palette.roof)
            top += setback.y
            builder.addBox(base: base + SIMD3<Float>(0, top, 0), size: SIMD3<Float>(w * 0.36, 3, d * 0.36),
                           yaw: yaw, side: palette.trim)
            builder.addBox(base: base + SIMD3<Float>(0, top + 3, 0), size: SIMD3<Float>(0.4, 6, 0.4),
                           yaw: yaw, side: palette.trim)
        } else {
            addRooftopClutter(builder, base: base + SIMD3<Float>(0, top, 0), w: w, d: d, yaw: yaw)
        }

        // Neon strip across the street-facing front, just under the parapet.
        if Float.random(in: 0...1, using: &rng) < 0.7 {
            let front = base + rotate(SIMD3<Float>(0, bodyHeight - 1.1, d / 2 + 0.08), yaw)
            builder.addBox(base: front, size: SIMD3<Float>(w * 0.75, 0.35, 0.12), yaw: yaw, side: randomNeon())
        }
        // Ground-floor awning.
        let awning = base + rotate(SIMD3<Float>(0, 3.0, d / 2 + 0.6), yaw)
        builder.addBox(base: awning, size: SIMD3<Float>(w * 0.6, 0.15, 1.2), yaw: yaw,
                       side: palette.umbrellas[Int.random(in: 0..<palette.umbrellas.count, using: &rng)])

        chunk(at: base).addCollider(size: SIMD3<Float>(w, bodyHeight, d),
                                    center: base + SIMD3<Float>(0, bodyHeight / 2, 0), yaw: yaw)
    }

    /// Glass curtain-wall tower on a pastel podium.
    private func addGlassTower(at base: SIMD3<Float>, footprint: Float, yaw: Float) {
        let builder = chunk(at: base).builder
        let glass = palette.glassFacades[Int.random(in: 0..<palette.glassFacades.count, using: &rng)]
        let podiumFacade = palette.facades[Int.random(in: 0..<palette.facades.count, using: &rng)]
        let w = footprint * Float.random(in: 0.7...0.9, using: &rng)
        let d = footprint * Float.random(in: 0.7...0.9, using: &rng)
        let height = Float.random(in: 32...72, using: &rng)

        builder.addBox(base: base, size: SIMD3<Float>(footprint * 0.98, 6.4, footprint * 0.98), yaw: yaw,
                       side: podiumFacade, top: palette.roof)
        builder.addBox(base: base + SIMD3<Float>(0, 6.4, 0), size: SIMD3<Float>(w, height, d), yaw: yaw,
                       side: glass, top: palette.roof)
        builder.addBox(base: base + SIMD3<Float>(0, 6.4 + height, 0), size: SIMD3<Float>(w * 0.85, 2, d * 0.85),
                       yaw: yaw, side: palette.trim)
        builder.addTube(path: [base + SIMD3<Float>(0, 8.4 + height, 0), base + SIMD3<Float>(0, 16 + height, 0)],
                        radii: [0.25, 0.08], sides: 5, material: palette.lampPost)
        if Float.random(in: 0...1, using: &rng) < 0.6 {
            // Neon crown band.
            builder.addBox(base: base + SIMD3<Float>(0, 6.4 + height - 0.8, 0),
                           size: SIMD3<Float>(w + 0.1, 0.3, d + 0.1), yaw: yaw, side: randomNeon())
        }
        chunk(at: base).addCollider(size: SIMD3<Float>(footprint * 0.98, 6.4 + height, footprint * 0.98),
                                    center: base + SIMD3<Float>(0, (6.4 + height) / 2, 0), yaw: yaw)
    }

    private func addRooftopClutter(_ builder: MeshBuilder, base: SIMD3<Float>, w: Float, d: Float, yaw: Float) {
        let units = Int.random(in: 1...3, using: &rng)
        for _ in 0..<units {
            let local = SIMD3<Float>(Float.random(in: -w * 0.3...w * 0.3, using: &rng), 0,
                                     Float.random(in: -d * 0.3...d * 0.3, using: &rng))
            builder.addBox(base: base + rotate(local, yaw), size: SIMD3<Float>(1.6, 1.1, 1.6), yaw: yaw,
                           side: palette.metalPlate)
        }
        if Float.random(in: 0...1, using: &rng) < 0.4 {
            let tank = base + rotate(SIMD3<Float>(w * 0.25, 0, -d * 0.25), yaw)
            builder.addTube(path: [tank, tank + SIMD3<Float>(0, 2.6, 0)], radii: [1.1, 1.1], sides: 10,
                            material: palette.rustyMetal[0], capTop: palette.rustyMetal[0])
        }
    }

    // MARK: - Plaza & parks

    private func buildPlaza(_ center: SIMD3<Float>) {
        let chunk = self.chunk(at: center)
        let builder = chunk.builder
        builder.addBox(base: center, size: SIMD3<Float>(spec.blockSize, curb, spec.blockSize),
                       side: palette.sidewalk, top: palette.plaza)
        chunk.addCollider(size: SIMD3<Float>(spec.blockSize, curb, spec.blockSize),
                          center: center + SIMD3<Float>(0, curb / 2, 0))

        // Fountain basin around the spinning test block.
        let floor = center + SIMD3<Float>(0, curb, 0)
        builder.addTube(path: [floor, floor + SIMD3<Float>(0, 0.6, 0)], radii: [5.5, 5.5], sides: 28,
                        material: palette.trim)
        builder.addTube(path: [floor, floor + SIMD3<Float>(0, 0.6, 0)], radii: [5.1, 5.1], sides: 28,
                        material: palette.trim, inward: true)
        builder.addAnnulus(center: floor + SIMD3<Float>(0, 0.6, 0), inner: 5.1, outer: 5.5, sides: 28,
                           material: palette.trim)
        builder.addDisk(center: floor + SIMD3<Float>(0, 0.42, 0), radius: 5.1, sides: 28, material: palette.water)
        chunk.addCollider(size: SIMD3<Float>(7.6, 0.6, 7.6), center: floor + SIMD3<Float>(0, 0.3, 0), yaw: Float.pi / 4)

        // Hero palms in a ring, benches facing the fountain.
        for k in 0..<8 {
            let angle = (Float(k) + 0.5) / 8 * 2 * Float.pi
            let position = floor + SIMD3<Float>(cos(angle), 0, sin(angle)) * 10.5
            addPalm(at: position, height: Float.random(in: 9...12, using: &rng), hero: true)
            let benchAngle = Float(k) / 8 * 2 * Float.pi
            let bench = floor + SIMD3<Float>(cos(benchAngle), 0, sin(benchAngle)) * 7.6
            builder.addBox(base: bench, size: SIMD3<Float>(2.2, 0.45, 0.6), yaw: -benchAngle + Float.pi / 2,
                           side: palette.wood)
        }
        // Corner planters.
        for sx: Float in [-1, 1] {
            for sz: Float in [-1, 1] {
                let planter = floor + SIMD3<Float>(sx * 12.5, 0, sz * 12.5)
                builder.addBox(base: planter, size: SIMD3<Float>(2.6, 0.6, 2.6), side: palette.trim, top: palette.grass)
                addShrub(at: planter + SIMD3<Float>(0, 0.6, 0), radius: 1.0, flowering: true)
                chunk.addCollider(size: SIMD3<Float>(2.6, 0.6, 2.6), center: planter + SIMD3<Float>(0, 0.3, 0))
            }
        }
        dressStreetEdges(center, lush: false)
    }

    private func buildPark(_ center: SIMD3<Float>) {
        let builder = chunk(at: center).builder
        let floor = center + SIMD3<Float>(0, curb + 0.01, 0)
        builder.addFlatRect(center: floor, width: 3, length: spec.blockSize - 2, material: palette.plaza)
        builder.addFlatRect(center: floor + SIMD3<Float>(0, 0.002, 0), width: spec.blockSize - 2, length: 3,
                            material: palette.plaza)
        let span = spec.blockSize / 2 - 2.5
        for _ in 0..<12 {
            var p = SIMD3<Float>(Float.random(in: -span...span, using: &rng), 0, Float.random(in: -span...span, using: &rng))
            if abs(p.x) < 2.5 { p.x += p.x < 0 ? -2.5 : 2.5 }
            if abs(p.z) < 2.5 { p.z += p.z < 0 ? -2.5 : 2.5 }
            addPalm(at: floor + p, height: Float.random(in: 7...12, using: &rng), hero: false)
        }
        for _ in 0..<26 {
            var p = SIMD3<Float>(Float.random(in: -span...span, using: &rng), 0, Float.random(in: -span...span, using: &rng))
            if abs(p.x) < 2.2 { p.x += p.x < 0 ? -2.2 : 2.2 }
            if abs(p.z) < 2.2 { p.z += p.z < 0 ? -2.2 : 2.2 }
            addShrub(at: floor + p, radius: Float.random(in: 0.6...1.4, using: &rng),
                     flowering: Float.random(in: 0...1, using: &rng) < 0.3)
        }
        for k in 0..<4 {
            let angle = Float(k) * Float.pi / 2
            let bench = floor + SIMD3<Float>(cos(angle), 0, sin(angle)) * 6 + SIMD3<Float>(-sin(angle), 0, cos(angle)) * 2.2
            builder.addBox(base: bench, size: SIMD3<Float>(2.2, 0.45, 0.6), yaw: -angle, side: palette.wood)
        }
    }

    // MARK: - Street dressing

    /// Palms (and shrubs) along all four sidewalk edges, street lamps on the corners.
    private func dressStreetEdges(_ center: SIMD3<Float>, lush: Bool) {
        let halfBlock = spec.blockSize / 2
        let inset: Float = 1.4
        let floor = center + SIMD3<Float>(0, curb, 0)
        let sides: [(SIMD3<Float>, SIMD3<Float>)] = [
            (SIMD3<Float>(1, 0, 0), SIMD3<Float>(0, 0, 1)), (SIMD3<Float>(-1, 0, 0), SIMD3<Float>(0, 0, 1)),
            (SIMD3<Float>(0, 0, 1), SIMD3<Float>(1, 0, 0)), (SIMD3<Float>(0, 0, -1), SIMD3<Float>(1, 0, 0))
        ]
        for (outward, along) in sides {
            var t = -halfBlock + 4
            while t <= halfBlock - 4 {
                let position = floor + outward * (halfBlock - inset) + along * t
                addPalm(at: position, height: Float.random(in: 7...11, using: &rng), hero: false)
                if lush || Float.random(in: 0...1, using: &rng) < 0.35 {
                    addShrub(at: position + along * (spec.palmSpacing / 2) + outward * -0.6,
                             radius: Float.random(in: 0.5...0.9, using: &rng),
                             flowering: Float.random(in: 0...1, using: &rng) < 0.35)
                }
                t += spec.palmSpacing
            }
        }
        for sx: Float in [-1, 1] {
            for sz: Float in [-1, 1] {
                addStreetLamp(at: floor + SIMD3<Float>(sx * (halfBlock - 0.8), 0, sz * (halfBlock - 0.8)),
                              facing: SIMD3<Float>(sx, 0, 0))
            }
        }
    }

    private func addPalm(at position: SIMD3<Float>, height: Float, hero: Bool) {
        let chunk = self.chunk(at: position)
        if hero, let heroPalm {
            let palm = heroPalm.clone()
            palm.simdTransform = Transform3D.place(position: position,
                                                   yaw: Float.random(in: 0..<(2 * Float.pi), using: &rng),
                                                   scale: height)
            heroNodes.append(palm)
        } else {
            chunk.builder.addPalm(base: position, height: height, trunk: palette.bark, frond: palette.frond, using: &rng)
        }
        chunk.addCollider(size: SIMD3<Float>(0.5, min(height, 4), 0.5), center: position + SIMD3<Float>(0, min(height, 4) / 2, 0))
    }

    private func addShrub(at position: SIMD3<Float>, radius: Float, flowering: Bool) {
        let index = flowering ? palette.shrubs.count - 1 : Int.random(in: 0..<(palette.shrubs.count - 1), using: &rng)
        chunk(at: position).builder.addShrub(base: position, radius: radius, material: palette.shrubs[index], using: &rng)
    }

    private func addStreetLamp(at base: SIMD3<Float>, facing: SIMD3<Float>) {
        let chunk = self.chunk(at: base)
        let builder = chunk.builder
        builder.addTube(path: [base, base + SIMD3<Float>(0, 6, 0)], radii: [0.12, 0.08], sides: 6,
                        material: palette.lampPost)
        let armEnd = base + SIMD3<Float>(0, 6, 0) + facing * 1.4
        builder.addBox(base: base + SIMD3<Float>(0, 5.9, 0) + facing * 0.7, size: SIMD3<Float>(1.4, 0.12, 0.12),
                       yaw: facing.z != 0 ? Float.pi / 2 : 0, side: palette.lampPost)
        builder.addBox(base: armEnd - SIMD3<Float>(0, 0.35, 0), size: SIMD3<Float>(0.6, 0.3, 0.35),
                       side: palette.lampGlow)
        chunk.addCollider(size: SIMD3<Float>(0.3, 6, 0.3), center: base + SIMD3<Float>(0, 3, 0))
    }

    private func randomNeon() -> SCNMaterial {
        palette.neon[Int.random(in: 0..<palette.neon.count, using: &rng)]
    }

    // MARK: - Edges of the map

    private func buildBeach() {
        let boardwalkStart = beachStart + 0.5
        let boardwalkWidth: Float = 6
        let segment: Float = 40
        var z = -half
        while z < half - 0.01 {
            let z1 = min(z + segment, half)
            let midZ = (z + z1) / 2
            // Boardwalk
            let boardwalk = SIMD3<Float>(boardwalkStart + boardwalkWidth / 2, 0, midZ)
            let chunk = self.chunk(at: boardwalk)
            chunk.builder.addBox(base: boardwalk, size: SIMD3<Float>(boardwalkWidth, 0.3, z1 - z),
                                 side: palette.wood, top: palette.boardwalk)
            chunk.addCollider(size: SIMD3<Float>(boardwalkWidth, 0.3, z1 - z), center: boardwalk + SIMD3<Float>(0, 0.15, 0))
            // Sand from the boardwalk to just past the shoreline.
            let sandStart = boardwalkStart + boardwalkWidth
            let sand = SIMD3<Float>((sandStart + shoreX + 4) / 2, 0.01, midZ)
            self.chunk(at: sand).builder.addFlatRect(center: sand, width: shoreX + 4 - sandStart, length: z1 - z,
                                                     material: palette.sand)
            // Grass verge between Ocean Drive and the boardwalk.
            let verge = SIMD3<Float>(beachStart + 0.25, 0.012, midZ)
            self.chunk(at: verge).builder.addFlatRect(center: verge, width: 0.5, length: z1 - z, material: palette.grass)
            // Invisible sea wall at the waterline.
            let wall = SIMD3<Float>(shoreX + 1, 3, midZ)
            self.chunk(at: wall).addCollider(size: SIMD3<Float>(2, 6, z1 - z), center: wall)
            z = z1
        }

        let sandMin = boardwalkStart + boardwalkWidth + 2
        for _ in 0..<34 {
            let p = SIMD3<Float>(Float.random(in: sandMin...(shoreX - 12), using: &rng), 0.01,
                                 Float.random(in: (-half + 8)...(half - 8), using: &rng))
            addPalm(at: p, height: Float.random(in: 8...13, using: &rng), hero: false)
        }
        for _ in 0..<18 {
            let p = SIMD3<Float>(Float.random(in: (sandMin + 6)...(shoreX - 6), using: &rng), 0.01,
                                 Float.random(in: (-half + 10)...(half - 10), using: &rng))
            let builder = chunk(at: p).builder
            builder.addTube(path: [p, p + SIMD3<Float>(0, 2.3, 0)], radii: [0.04, 0.04], sides: 5, material: palette.trim)
            builder.addCone(base: p + SIMD3<Float>(0, 2.0, 0), radius: 1.5, height: 0.5, sides: 8,
                            material: palette.umbrellas[Int.random(in: 0..<palette.umbrellas.count, using: &rng)])
        }
        for k in 0..<3 {
            let p = SIMD3<Float>(shoreX - 16, 0.01, -120 + Float(k) * 120)
            addLifeguardTower(at: p, color: palette.facades[(k * 2) % palette.facades.count])
        }
    }

    private func addLifeguardTower(at base: SIMD3<Float>, color: SCNMaterial) {
        let chunk = self.chunk(at: base)
        let builder = chunk.builder
        for sx: Float in [-1, 1] {
            for sz: Float in [-1, 1] {
                builder.addBox(base: base + SIMD3<Float>(sx * 1.1, 0, sz * 1.1), size: SIMD3<Float>(0.2, 2.2, 0.2),
                               side: palette.wood)
            }
        }
        builder.addBox(base: base + SIMD3<Float>(0, 2.2, 0), size: SIMD3<Float>(3, 0.2, 3), side: palette.wood)
        builder.addBox(base: base + SIMD3<Float>(0, 2.4, 0), size: SIMD3<Float>(2.6, 2, 2.6), side: color,
                       top: palette.trim)
        builder.addBox(base: base + SIMD3<Float>(0, 4.4, 0), size: SIMD3<Float>(3.2, 0.25, 3.2), side: randomNeon())
        chunk.addCollider(size: SIMD3<Float>(3, 4.6, 3), center: base + SIMD3<Float>(0, 2.3, 0))
    }

    private func makeOcean() -> SCNNode? {
        guard spec.beach else { return nil }
        let builder = MeshBuilder()
        builder.addFlatRect(center: SIMD3<Float>(shoreX + 450, 0.06, 0), width: 900, length: 1600,
                            material: palette.water)
        let node = builder.makeNode(name: "Ocean")
        node?.castsShadow = false
        return node
    }

    private func buildIndustrialYard() {
        let yardEnd = -(cityEdge + spec.roadWidth)
        let tile: Float = 40
        var x = -half
        while x < yardEnd - 0.01 {
            let x1 = min(x + tile, yardEnd)
            var z = -half
            while z < half - 0.01 {
                let z1 = min(z + tile, half)
                let center = SIMD3<Float>((x + x1) / 2, 0.008, (z + z1) / 2)
                chunk(at: center).builder.addFlatRect(center: center, width: x1 - x, length: z1 - z,
                                                      material: palette.roadDamaged)
                z = z1
            }
            x = x1
        }

        let warehouses: [(SIMD3<Float>, SIMD3<Float>)] = [
            (SIMD3<Float>(-174, 0, -110), SIMD3<Float>(24, 9, 40)),
            (SIMD3<Float>(-174, 0, 95), SIMD3<Float>(24, 8, 34))
        ]
        for (base, size) in warehouses {
            let yard = self.chunk(at: base)
            yard.builder.addBox(base: base, size: size, side: palette.roof, top: palette.metalPlate)
            yard.builder.addBox(base: base + SIMD3<Float>(size.x / 2 + 0.05, 0, 0), size: SIMD3<Float>(0.1, 5, 8),
                                 side: palette.rustyMetal[1])
            yard.addCollider(size: size, center: base + SIMD3<Float>(0, size.y / 2, 0))
        }

        let containerSize = SIMD3<Float>(2.44, 2.59, 6.06)
        var cx = -190 as Float
        while cx < yardEnd - 6 {
            var cz = -185 as Float
            while cz < 185 {
                let insideWarehouse = warehouses.contains { base, size in
                    abs(cx - base.x) < size.x / 2 + 3 && abs(cz - base.z) < size.z / 2 + 5
                }
                if !insideWarehouse, Float.random(in: 0...1, using: &rng) < 0.7 {
                    let stack = Int.random(in: 1...3, using: &rng)
                    let base = SIMD3<Float>(cx, 0, cz)
                    let yard = self.chunk(at: base)
                    for level in 0..<stack {
                        yard.builder.addBox(base: base + SIMD3<Float>(0, Float(level) * containerSize.y, 0),
                                             size: containerSize,
                                             side: palette.rustyMetal[Int.random(in: 0..<palette.rustyMetal.count, using: &rng)])
                    }
                    let height = Float(stack) * containerSize.y
                    yard.addCollider(size: SIMD3<Float>(containerSize.x, height, containerSize.z),
                                      center: base + SIMD3<Float>(0, height / 2, 0))
                }
                cz += 9
            }
            cx += 6
        }
    }

    /// Palm boulevards and striped parking lots north and south of the grid.
    private func buildOuterBoulevards() {
        let start = cityEdge + spec.roadWidth + 2
        for sign: Float in [-1, 1] {
            var x = -cityEdge
            while x <= cityEdge {
                addPalm(at: SIMD3<Float>(x, 0, sign * start), height: Float.random(in: 8...12, using: &rng), hero: false)
                addShrub(at: SIMD3<Float>(x + 4, 0, sign * start), radius: 0.8,
                         flowering: Float.random(in: 0...1, using: &rng) < 0.4)
                x += 9
            }
            // Parking bays.
            var px = -cityEdge + 6
            while px < cityEdge - 6 {
                let stripe = SIMD3<Float>(px, 0.015, sign * (start + 14))
                chunk(at: stripe).builder.addFlatRect(center: stripe, width: 0.12, length: 5, material: palette.paintWhite)
                px += 2.8
            }
        }
    }

    // MARK: - Helpers

    private func makeRoadNetwork() -> RoadNetwork {
        var centers: [SIMD2<Float>] = []
        for bx in -spec.gridRadius...spec.gridRadius {
            for bz in -spec.gridRadius...spec.gridRadius {
                centers.append(SIMD2<Float>(Float(bx) * pitch, Float(bz) * pitch))
            }
        }
        return RoadNetwork(lines: roadLines, reach: cityEdge + spec.roadWidth, roadWidth: spec.roadWidth,
                           laneOffset: 1.6, blockCenters: centers, blockSize: spec.blockSize,
                           sidewalkPath: spec.blockSize / 2 - 0.6, curbHeight: curb,
                           beachStart: beachStart, shoreX: shoreX, worldHalf: half)
    }

    /// Rotates a local offset by `yaw` using the same axes as `MeshBuilder.addBox`.
    private func rotate(_ local: SIMD3<Float>, _ yaw: Float) -> SIMD3<Float> {
        let c = cos(yaw), s = sin(yaw)
        return SIMD3<Float>(c * local.x + s * local.z, local.y, -s * local.x + c * local.z)
    }
}
