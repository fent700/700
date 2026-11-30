import Foundation
import SceneKit
import UIKit
import simd

/// A building piece cut from a city kit: base at y = 0, centred on x/z, unscaled.
struct KitPrototype {
    let geometry: SCNGeometry
    let size: SIMD3<Float>
}

/// Collision shapes for one physics body, gathered before the body is built.
private struct ColliderSet {
    var shapes: [SCNPhysicsShape] = []
    var transforms: [NSValue] = []

    var isEmpty: Bool { shapes.isEmpty }

    mutating func addBox(size: SIMD3<Float>, center: SIMD3<Float>, yaw: Float = 0) {
        guard size.x > 0.01, size.y > 0.01, size.z > 0.01 else { return }
        let box = SCNBox(width: CGFloat(size.x), height: CGFloat(size.y), length: CGFloat(size.z), chamferRadius: 0)
        shapes.append(SCNPhysicsShape(geometry: box, options: nil))
        var matrix = Transform3D.rotationY(yaw)
        matrix.columns.3 = SIMD4<Float>(center.x, center.y, center.z, 1)
        transforms.append(NSValue(scnMatrix4: SCNMatrix4(matrix)))
    }

    /// Upright cylinder standing on `base` (poles and trunks: round, so glancing hits slide off).
    mutating func addCylinder(radius: Float, height: Float, base: SIMD3<Float>) {
        guard radius > 0.01, height > 0.01 else { return }
        let cylinder = SCNCylinder(radius: CGFloat(radius), height: CGFloat(height))
        shapes.append(SCNPhysicsShape(geometry: cylinder, options: nil))
        transforms.append(NSValue(scnMatrix4: SCNMatrix4MakeTranslation(base.x, base.y + height / 2, base.z)))
    }

    mutating func addSphere(radius: Float, center: SIMD3<Float>) {
        guard radius > 0.05 else { return }
        shapes.append(SCNPhysicsShape(geometry: SCNSphere(radius: CGFloat(radius)), options: nil))
        transforms.append(NSValue(scnMatrix4: SCNMatrix4MakeTranslation(center.x, center.y, center.z)))
    }

    func makeNode(name: String, friction: CGFloat, restitution: CGFloat, category: Int, collision: Int) -> SCNNode? {
        guard !shapes.isEmpty else { return nil }
        let body = SCNPhysicsBody(type: .static, shape: SCNPhysicsShape(shapes: shapes, transforms: transforms))
        body.friction = friction
        body.restitution = restitution
        body.categoryBitMask = category
        body.collisionBitMask = collision
        body.contactTestBitMask = 0
        let node = SCNNode()
        node.name = name
        node.physicsBody = body
        return node
    }
}

/// Static content and colliders for one square chunk of the world before batching.
private final class CityChunk {
    let content = SCNNode()
    /// Everything that stands up (buildings, palms, shrubs, lamps, props): casts shadows.
    let builder = MeshBuilder()
    /// Flat ground (asphalt, road paint, sidewalk slabs, grass, sand, water): receives
    /// shadows but is left out of the shadow passes entirely.
    let ground = MeshBuilder()
    /// Shrubs and leaf cards: batched on their own, never vertex-cluster simplified
    /// (it would turn alpha cards into slabs), hidden beyond the far LOD distance.
    let foliage = SCNNode()
    let leafCards = MeshBuilder()
    /// Buildings, slabs, walls.
    var structures = ColliderSet()
    /// Palm trunks and lamp posts (cylinders, bouncier).
    var poles = ColliderSet()
    /// Camera-only volumes: shrubs and palm crowns.
    var blockers = ColliderSet()

    func addCollider(size: SIMD3<Float>, center: SIMD3<Float>, yaw: Float = 0) {
        structures.addBox(size: size, center: center, yaw: yaw)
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
/// - every block: sidewalk with a planter strip along the curb (palms in tree
///   pits, shrub beds between them, lamps on the corners); see `RoadNetwork`
/// - roads: dashed centre lines and zebra crossings
/// - east: Ocean Drive, boardwalk, beach, umbrellas, lifeguard towers, ocean
/// - west: industrial yard with container stacks and warehouses
/// - north/south: palm boulevards on raised grass verges, parking lots
///
/// Vegetation only goes where `VegetationZones` allows it (grass parcels,
/// planter beds, tree pits, sand for palms).
final class CityGridBuilder {
    private let spec: CityAssetSpec
    private let palette: MaterialPalette
    private let landmarks: [KitPrototype]
    private let tallBuildings: [KitPrototype]
    private let lowBuildings: [KitPrototype]
    private let heroPalm: SCNNode?
    private let props: CityProps
    /// Heavy foliage models are rationed (triangle budget): ferns ~17k, pack bushes ~11k triangles each.
    private var fernBudget = 14
    private var bushBudget = 16
    /// When set, every chunk also gets mid / far LOD meshes (see LODSystem).
    private let lodMaterials: LODMaterials?

    private var rng: SeededGenerator
    private var chunks: [ChunkKey: CityChunk] = [:]
    private var chunkOrder: [ChunkKey] = []
    private var heroNodes: [SCNNode] = []
    private var lampHeads: [SIMD3<Float>] = []
    private var landmarkCursor = 0
    private var zones = VegetationZones()
    /// Crates, barriers, dumpsters… (police take cover behind them).
    private var covers: [CoverPoint] = []
    /// Trees, palms and shrubs (w = 1 tree / palm, 0.4 shrub): where pollen and leaves drift.
    private var vegetation: [SIMD4<Float>] = []
    private var coverMaterials: CoverProps.Materials {
        CoverProps.Materials(wood: palette.wood, concrete: palette.roof, steel: palette.metalPlate,
                             paint: palette.rustyMetal)
    }

    private let half = GameConfig.worldSize / 2
    private var pitch: Float { spec.blockSize + spec.roadWidth }
    private var curb: Float { spec.sidewalkHeight }
    private var halfBlock: Float { spec.blockSize / 2 }
    /// Pedestrian loop (half-size), centre of the walking zone.
    private var walkLine: Float { halfBlock - 2.05 }
    /// Centre line of the planter strip along the curb.
    private var stripLine: Float { halfBlock - 0.65 }
    private let stripWidth: Float = 0.8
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
         buildings: [KitPrototype], heroPalm: SCNNode?, props: CityProps = CityProps(),
         lodMaterials: LODMaterials? = nil) {
        self.spec = spec
        self.props = props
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
        excludeRoads()
        layGround()
        for blockX in -spec.gridRadius...spec.gridRadius {
            for blockZ in -spec.gridRadius...spec.gridRadius {
                buildBlock(blockX, blockZ)
            }
        }
        paintRoads()
        placeManholes()
        if spec.beach { buildBeach() }
        if spec.industrialYard { buildIndustrialYard() }
        buildOuterBoulevards()
        #if DEBUG
        print("[City] vegetation: \(zones.accepted) placed, \(zones.rejected) rejected by spawn zones")
        #endif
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
        for key in chunkOrder {
            guard let chunk = chunks[key] else { continue }
            let name = "CityChunk_\(key.x)_\(key.z)"
            let root = SCNNode()
            root.name = name
            var bindings: [(node: SCNNode, set: LODGeometrySet)] = []
            var bounds = AxisBounds()

            // Standing geometry: merged by material, casts shadows.
            if let procedural = chunk.builder.makeNode(name: "\(name).procedural") {
                chunk.content.addChildNode(procedural)
            }
            if !chunk.content.childNodes.isEmpty {
                let batched = StaticBatcher.batch(chunk.content, name: "\(name).casters")
                root.addChildNode(batched.node)
                drawCalls += batched.drawCalls
                triangles += batched.triangles
                bounds.formUnion(batched.soup.bounds())
                if let lodMaterials, let geometryNode = batched.geometryNode, let high = geometryNode.geometry {
                    bindings.append((geometryNode, makeLODSet(high: high, soup: batched.soup, materials: lodMaterials)))
                }
            }

            // Foliage: its own batch; full detail out to the far distance, then hidden.
            if let cards = chunk.leafCards.makeNode(name: "\(name).leafCards") {
                chunk.foliage.addChildNode(cards)
            }
            if !chunk.foliage.childNodes.isEmpty {
                let batched = StaticBatcher.batch(chunk.foliage, name: "\(name).foliage")
                root.addChildNode(batched.node)
                drawCalls += batched.drawCalls
                triangles += batched.triangles
                bounds.formUnion(batched.soup.bounds())
                if lodMaterials != nil, let geometryNode = batched.geometryNode, let high = geometryNode.geometry {
                    bindings.append((geometryNode, LODGeometrySet(high: high, mid: nil, far: nil, hideWhenFar: true)))
                }
            }

            // Flat ground: already one element per material; never drawn into shadow maps.
            if let groundNode = chunk.ground.makeNode(name: "\(name).ground"), let high = groundNode.geometry {
                groundNode.castsShadow = false
                groundNode.categoryBitMask |= LightCategory.nightLit       // street lamps and headlights land here
                root.addChildNode(groundNode)
                drawCalls += high.elements.count
                let soup = TriangleSoup()
                _ = soup.append(high, transform: matrix_identity_float4x4)
                triangles += soup.triangleCount
                bounds.formUnion(soup.bounds())
                if let lodMaterials {
                    bindings.append((groundNode, makeLODSet(high: high, soup: soup, materials: lodMaterials)))
                }
            }

            nodes.append(root)
            if !bounds.isEmpty {
                lods.append(ChunkLOD(root: root, bindings: bindings, bounds: bounds))
            }

            if let node = chunk.structures.makeNode(name: "\(name).structures", friction: 0.5, restitution: 0.3,
                                                    category: PhysicsCategory.world,
                                                    collision: PhysicsCategory.all) {
                colliders.append(node)
            }
            if let node = chunk.poles.makeNode(name: "\(name).poles", friction: 0.3, restitution: 0.45,
                                               category: PhysicsCategory.world, collision: PhysicsCategory.all) {
                colliders.append(node)
            }
            if let node = chunk.blockers.makeNode(name: "\(name).cameraBlockers", friction: 0, restitution: 0,
                                                  category: PhysicsCategory.cameraBlocker, collision: 0) {
                colliders.append(node)
            }
        }
        return CityAsset(chunks: nodes, colliders: colliders, heroNodes: heroNodes, ocean: makeOcean(),
                         water: palette.water, drawCallEstimate: drawCalls + heroNodes.count * 3,
                         triangleCount: triangles, chunkLODs: lods, roads: makeRoadNetwork(), lampHeads: lampHeads,
                         coverPoints: covers, vegetationPoints: vegetation)
    }

    /// Mid: ~35 cm clusters with lighter materials. Far: ~1.6 m clusters,
    /// texture-free vertex colours (no normal / clear-coat / roughness sampling).
    private func makeLODSet(high: SCNGeometry, soup: TriangleSoup, materials: LODMaterials) -> LODGeometrySet {
        let render = RenderSettings.current
        let mid = soup.simplified(cellSize: render.cityMidCell)
            .makeGeometry(materialMap: { materials.mid(for: $0) })
        let far = soup.simplified(cellSize: render.cityFarCell)
            .makeVertexColorGeometry(matte: materials.farMatte, glossy: materials.farGlossy,
                                     shading: { materials.farShading(for: $0) })
        return LODGeometrySet(high: high, mid: mid, far: far, hideWhenFar: false)
    }

    // MARK: - Ground & roads

    /// No vegetation on any road, with a 10 cm margin each side.
    private func excludeRoads() {
        let reach = cityEdge + spec.roadWidth
        for line in roadLines {
            zones.addExclusion(center: SIMD3<Float>(line, 0, 0), size: SIMD2<Float>(spec.roadWidth + 0.2, 2 * reach))
            zones.addExclusion(center: SIMD3<Float>(0, 0, line), size: SIMD2<Float>(2 * reach, spec.roadWidth + 0.2))
        }
    }

    private func layGround() {
        let tile: Float = 40
        var x = -half
        while x < beachStart - 0.01 {
            let x1 = min(x + tile, beachStart)
            var z = -half
            while z < half - 0.01 {
                let z1 = min(z + tile, half)
                let center = SIMD3<Float>((x + x1) / 2, 0, (z + z1) / 2)
                chunk(at: center).ground.addFlatRect(center: center, width: x1 - x, length: z1 - z,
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
                    let alongX = SIMD3<Float>(mid, y, line)
                    let a = chunk(at: alongZ).ground, b = chunk(at: alongX).ground
                    a.withAtlasUV(palette.paintYellowUV) {
                        a.addFlatRect(center: alongZ, width: 0.18, length: 3, material: palette.paint)
                    }
                    b.withAtlasUV(palette.paintYellowUV) {
                        b.addFlatRect(center: alongX, width: 3, length: 0.18, material: palette.paint)
                    }
                }
                t += 6
            }
        }

        // Zebra crossings on every approach to every intersection.
        let offset = halfRoad + 1.6
        for lx in lines {
            for lz in lines {
                for direction: Float in [-1, 1] {
                    for stripe in 0..<9 {
                        let across = -halfRoad + 0.6 + Float(stripe) * ((spec.roadWidth - 1.2) / 8)
                        // Road running along z (at x = lx), crossing just north/south of the junction.
                        let a = SIMD3<Float>(lx + across, y, lz + direction * offset)
                        // Road running along x (at z = lz).
                        let b = SIMD3<Float>(lx + direction * offset, y, lz + across)
                        let ga = chunk(at: a).ground, gb = chunk(at: b).ground
                        ga.withAtlasUV(palette.paintWhiteUV) {
                            ga.addFlatRect(center: a, width: 0.5, length: 2.4, material: palette.paint)
                        }
                        gb.withAtlasUV(palette.paintWhiteUV) {
                            gb.addFlatRect(center: b, width: 2.4, length: 0.5, material: palette.paint)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Blocks

    private func buildBlock(_ blockX: Int, _ blockZ: Int) {
        let center = SIMD3<Float>(Float(blockX) * pitch, 0, Float(blockZ) * pitch)
        let ring = max(abs(blockX), abs(blockZ))
        excludeWalkways(around: center)

        if ring == 0 {
            buildPlaza(center)
            return
        }
        let isPark = ring == spec.gridRadius && (blockX == 0 || blockZ == 0)
        let chunk = self.chunk(at: center)

        // Raised sidewalk slab (parks get their lawn on top, inside the sidewalk ring).
        chunk.ground.addBox(base: center, size: SIMD3<Float>(spec.blockSize, curb, spec.blockSize),
                            side: palette.sidewalk, top: palette.sidewalk)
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

    /// The pedestrian walking lanes round the block and the corner landings
    /// where people step off to cross: always clear of plants.
    private func excludeWalkways(around center: SIMD3<Float>) {
        let sides: [SIMD3<Float>] = [SIMD3<Float>(1, 0, 0), SIMD3<Float>(-1, 0, 0),
                                     SIMD3<Float>(0, 0, 1), SIMD3<Float>(0, 0, -1)]
        for outward in sides {
            let along = abs(outward.x) > 0.5 ? SIMD2<Float>(1.5, spec.blockSize) : SIMD2<Float>(spec.blockSize, 1.5)
            zones.addExclusion(center: center + outward * walkLine, size: along)
        }
        let corner = halfBlock - 1.35
        for sx: Float in [-1, 1] {
            for sz: Float in [-1, 1] {
                zones.addExclusion(center: center + SIMD3<Float>(sx * corner, 0, sz * corner), size: SIMD2<Float>(3, 3))
            }
        }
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
                // Now and then a service / construction lot instead of a building:
                // barriers, crates, pallets, a dumpster (cover for gunfights).
                if roll > (downtown ? 0.93 : 0.86) {
                    addCoverLot(at: position, size: lot, yaw: yaw)
                    continue
                }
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

    private func addCoverLot(at position: SIMD3<Float>, size: Float, yaw: Float) {
        let chunk = self.chunk(at: position)
        chunk.ground.addFlatRect(center: position + SIMD3<Float>(0, 0.012, 0), width: size * 0.96, length: size * 0.96,
                                 yaw: yaw, material: palette.roadDamaged)
        let result = CoverProps.lot(chunk.builder, coverMaterials, center: position, size: size, yaw: yaw, rng: &rng)
        for (center, boxSize, boxYaw) in result.boxes {
            chunk.addCollider(size: boxSize, center: center, yaw: boxYaw)
        }
        covers.append(contentsOf: result.covers)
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
            let builder = chunk(at: position).builder
            builder.withAtlasUV(randomNeonUV()) {
                builder.addBox(base: sign, size: SIMD3<Float>(width, 1.2, 0.25), yaw: yaw, side: palette.emissive)
            }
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
            builder.withAtlasUV(randomNeonUV()) {
                builder.addBox(base: front, size: SIMD3<Float>(w * 0.75, 0.35, 0.12), yaw: yaw, side: palette.emissive)
            }
        }
        // Ground-floor awning.
        let awning = base + rotate(SIMD3<Float>(0, 3.0, d / 2 + 0.6), yaw)
        builder.withAtlasUV(randomAwningUV()) {
            builder.addBox(base: awning, size: SIMD3<Float>(w * 0.6, 0.15, 1.2), yaw: yaw, side: palette.awnings)
        }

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
            builder.withAtlasUV(randomNeonUV()) {
                builder.addBox(base: base + SIMD3<Float>(0, 6.4 + height - 0.8, 0),
                               size: SIMD3<Float>(w + 0.1, 0.3, d + 0.1), yaw: yaw, side: palette.emissive)
            }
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
        chunk.ground.addBox(base: center, size: SIMD3<Float>(spec.blockSize, curb, spec.blockSize),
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
        chunk.ground.addDisk(center: floor + SIMD3<Float>(0, 0.42, 0), radius: 5.1, sides: 28, material: palette.water)
        chunk.addCollider(size: SIMD3<Float>(7.6, 0.6, 7.6), center: floor + SIMD3<Float>(0, 0.3, 0), yaw: Float.pi / 4)

        // Paved plaza: hero palms stand in tree grates; nothing grows round the fountain.
        zones.addParcel(center: floor, size: SIMD2<Float>(23, 23), palms: true, shrubs: false)
        zones.addExclusion(center: floor, size: SIMD2<Float>(12, 12))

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
        // Corner planters, inside the pedestrian loop so nobody walks through them.
        for sx: Float in [-1, 1] {
            for sz: Float in [-1, 1] {
                let planter = floor + SIMD3<Float>(sx * 10, 0, sz * 10)
                builder.withAtlasUV(palette.foliageUV(.mulch, shade: 0.45)) {
                    builder.addBox(base: planter, size: SIMD3<Float>(2.6, 0.6, 2.6), side: palette.trim,
                                   top: palette.foliage)
                }
                chunk.addCollider(size: SIMD3<Float>(2.6, 0.6, 2.6), center: planter + SIMD3<Float>(0, 0.3, 0))
                zones.addParcel(center: planter, size: SIMD2<Float>(2.4, 2.4), palms: false, shrubs: true)
                addShrub(at: planter + SIMD3<Float>(0, 0.6, 0), radius: 1.0, flowering: sx * sz < 0, setting: .garden)
            }
        }
        // Mossy stone sphere bollards along the plaza edge, leaving the crossings open.
        for side in 0..<4 {
            let normal = [SIMD3<Float>(1, 0, 0), SIMD3<Float>(-1, 0, 0), SIMD3<Float>(0, 0, 1), SIMD3<Float>(0, 0, -1)][side]
            let along = SIMD3<Float>(abs(normal.z), 0, abs(normal.x))
            for t: Float in [-8.2, -6.2, -4.2, 4.2, 6.2, 8.2] {
                let base = floor + normal * 11.6 + along * t
                builder.addSphere(center: base + SIMD3<Float>(0, 0.34, 0), radius: 0.34, material: palette.mossStone)
                chunk.poles.addCylinder(radius: 0.34, height: 0.68, base: base)
            }
        }
        dressStreetEdges(center, lush: false)
    }

    private func buildPark(_ center: SIMD3<Float>) {
        let chunk = self.chunk(at: center)
        let floor = center + SIMD3<Float>(0, curb, 0)
        let inner = spec.blockSize - 2 * spec.sidewalkWidth
        // Lawn inside the sidewalk ring, crossed by two paths.
        chunk.ground.addBox(base: floor, size: SIMD3<Float>(inner, 0.04, inner), side: palette.sidewalk, top: palette.grass)
        chunk.ground.addFlatRect(center: floor + SIMD3<Float>(0, 0.045, 0), width: 3, length: inner,
                                 material: palette.plaza)
        chunk.ground.addFlatRect(center: floor + SIMD3<Float>(0, 0.047, 0), width: inner, length: 3,
                                 material: palette.plaza)
        zones.addParcel(center: floor, size: SIMD2<Float>(inner - 0.6, inner - 0.6), palms: true, shrubs: true)
        zones.addExclusion(center: floor, size: SIMD2<Float>(3.6, inner))
        zones.addExclusion(center: floor, size: SIMD2<Float>(inner, 3.6))

        var benches: [(SIMD3<Float>, Float)] = []
        for k in 0..<4 {
            let angle = Float(k) * Float.pi / 2
            let bench = floor + SIMD3<Float>(cos(angle), 0, sin(angle)) * 6 + SIMD3<Float>(-sin(angle), 0, cos(angle)) * 2.2
            benches.append((bench, -angle))
            zones.addExclusion(center: bench, size: SIMD2<Float>(2.8, 2.8))
        }

        let span = inner / 2 - 1.0
        let lawn = floor + SIMD3<Float>(0, 0.04, 0)
        for _ in 0..<12 {
            for _ in 0..<3 {     // a few tries: the zones reject spots on the paths
                let p = SIMD3<Float>(Float.random(in: -span...span, using: &rng), 0,
                                     Float.random(in: -span...span, using: &rng))
                // Only the modelled palms (the generated card-frond ones looked fake).
                if !props.palms.isEmpty, Float.random(in: 0...1, using: &rng) < 0.6 {
                    let palm = props.palms[Int.random(in: 0..<props.palms.count, using: &rng)]
                    if addTreeInstance(palm, at: lawn + p, height: Float.random(in: 8...11, using: &rng),
                                       trunk: 0.22, crown: 2.4) { break }
                } else { break }
            }
        }
        for _ in 0..<26 {
            for _ in 0..<3 {
                let p = SIMD3<Float>(Float.random(in: -span...span, using: &rng), 0,
                                     Float.random(in: -span...span, using: &rng))
                if addShrub(at: lawn + p, radius: Float.random(in: 0.6...1.3, using: &rng),
                            flowering: Float.random(in: 0...1, using: &rng) < 0.3, setting: .garden) { break }
            }
        }
        for (bench, yaw) in benches {
            chunk.builder.addBox(base: bench, size: SIMD3<Float>(2.2, 0.45, 0.6), yaw: yaw, side: palette.wood)
        }
        // Two shade trees and a rock garden.
        for k in 0..<min(2, props.trees.count) {
            for _ in 0..<4 {
                let p = SIMD3<Float>(Float.random(in: -span...span, using: &rng), 0, Float.random(in: -span...span, using: &rng))
                if addTreeInstance(props.trees[(k + Int(center.x / 40 + 7)) % props.trees.count], at: lawn + p,
                                   height: Float.random(in: 6...8, using: &rng), trunk: 0.3, crown: 2.6) { break }
            }
        }
        if let rocks = props.rocks {
            let corner = lawn + SIMD3<Float>(span - 1.2, 0, -(span - 1.2)) * (center.z > 0 ? -1 : 1)
            if zones.allows(.shrub, at: corner, radius: 1.3) {
                let size: Float = 2.6
                placeStatic(rocks, at: corner - SIMD3<Float>(0, 0.08, 0), yaw: Float.random(in: 0..<6.28, using: &rng),
                            scale: size)
                let extent = footprint(of: rocks, scale: size)
                chunk.addCollider(size: SIMD3<Float>(extent.x * 0.7, extent.y, extent.z * 0.7),
                                  center: corner + SIMD3<Float>(0, extent.y / 2, 0))
                zones.addExclusion(center: corner, size: SIMD2<Float>(extent.x, extent.z))
            }
        }
    }

    // MARK: - Street dressing

    /// The planter strip along all four curbs: palms in tree pits, shrub beds
    /// between them (stopping short of the corners, where people cross), and
    /// street lamps on the corners.
    private func dressStreetEdges(_ center: SIMD3<Float>, lush: Bool) {
        let floor = center + SIMD3<Float>(0, curb, 0)
        let end = halfBlock - 3.6
        let pit: Float = 0.75
        let count = max(Int((2 * end) / spec.palmSpacing) + 1, 1)
        var palmSpots: [Float] = []
        for k in 0..<count { palmSpots.append((Float(k) - Float(count - 1) / 2) * spec.palmSpacing) }
        let sides: [(SIMD3<Float>, SIMD3<Float>)] = [
            (SIMD3<Float>(1, 0, 0), SIMD3<Float>(0, 0, 1)), (SIMD3<Float>(-1, 0, 0), SIMD3<Float>(0, 0, 1)),
            (SIMD3<Float>(0, 0, 1), SIMD3<Float>(1, 0, 0)), (SIMD3<Float>(0, 0, -1), SIMD3<Float>(1, 0, 0))
        ]
        let builder = chunk(at: center).builder
        let mulch = palette.foliageUV(.mulch, shade: 0.5)
        for (outward, along) in sides {
            let alongX = abs(along.x) > 0.5
            let yaw: Float = alongX ? 0 : Float.pi / 2
            func footprint(_ length: Float) -> SIMD2<Float> {
                alongX ? SIMD2<Float>(length, stripWidth) : SIMD2<Float>(stripWidth, length)
            }
            let line = floor + outward * stripLine

            for t in palmSpots {
                let spot = line + along * t
                zones.addParcel(center: spot, size: footprint(2 * pit), palms: true, shrubs: false)
                addPalm(at: spot, height: Float.random(in: 7...11, using: &rng), hero: false)
            }

            // Beds between the tree pits.
            var edges: [Float] = [-end]
            for t in palmSpots {
                edges.append(t - pit)
                edges.append(t + pit)
            }
            edges.append(end)
            var k = 0
            while k + 1 < edges.count {
                let a = edges[k], b = edges[k + 1]
                k += 2
                let length = b - a
                guard length > 0.9 else { continue }
                let bed = line + along * ((a + b) / 2)
                builder.withAtlasUV(mulch) {
                    builder.addBox(base: bed, size: SIMD3<Float>(length, 0.12, stripWidth), yaw: yaw,
                                   side: palette.trim, top: palette.foliage)
                }
                zones.addParcel(center: bed, size: footprint(length), palms: false, shrubs: true)
                let slots = max(Int(length / 1.6), 1)
                for slot in 0..<slots {
                    guard lush || Float.random(in: 0...1, using: &rng) < 0.5 else { continue }
                    let t = a + (Float(slot) + 0.5) * (length / Float(slots)) + Float.random(in: -0.2...0.2, using: &rng)
                    addShrub(at: line + along * t + SIMD3<Float>(0, 0.12, 0),
                             radius: Float.random(in: 0.3...0.38, using: &rng),
                             flowering: Float.random(in: 0...1, using: &rng) < 0.3)
                }
            }
        }
        for sx: Float in [-1, 1] {
            for sz: Float in [-1, 1] {
                addStreetLamp(at: floor + SIMD3<Float>(sx * stripLine, 0, sz * stripLine), facing: SIMD3<Float>(sx, 0, 0))
            }
        }
    }

    /// Places a palm if the zones allow it. Trunks get a cylinder collider to
    /// full height (cars glance off; the camera pulls in), crowns a camera blocker.
    @discardableResult
    private func addPalm(at position: SIMD3<Float>, height: Float, hero: Bool) -> Bool {
        guard zones.allows(.palm, at: position, radius: 0.3) else { return false }
        let chunk = self.chunk(at: position)
        // Only the modelled hero palms now: the generated ones (flat card fronds
        // on plain cylinders) looked fake in the streets, beach and boulevards.
        guard hero, let heroPalm else { return false }
        let palm = heroPalm.clone()
        palm.simdTransform = Transform3D.place(position: position,
                                               yaw: Float.random(in: 0..<(2 * Float.pi), using: &rng),
                                               scale: height)
        heroNodes.append(palm)
        vegetation.append(SIMD4<Float>(position, 1))
        chunk.poles.addCylinder(radius: 0.22, height: height * 0.92, base: position)
        chunk.blockers.addSphere(radius: height * 0.28, center: position + SIMD3<Float>(0, height * 0.92, 0))
        return true
    }

    enum ShrubSetting {
        /// Street planter strips: grass tufts and leaf-card shrubs.
        case planter
        /// Parks and the plaza: ferns and the bush pack too.
        case garden
    }

    /// Places a shrub if the zones allow its whole footprint: a loaded bush model
    /// (fern, pack bush or grass tuft, instanced into the chunk's foliage batch) or
    /// a procedural leaf-card cluster. Flowering shrubs are bougainvillea / hibiscus cards.
    @discardableResult
    private func addShrub(at position: SIMD3<Float>, radius: Float, flowering: Bool,
                          setting: ShrubSetting = .planter) -> Bool {
        guard zones.allows(.shrub, at: position, radius: radius * 0.9) else { return false }
        let chunk = self.chunk(at: position)
        let yaw = Float.random(in: 0..<(2 * Float.pi), using: &rng)
        let roll = Float.random(in: 0...1, using: &rng)
        var prototype: SCNNode?
        var height = radius * 1.7
        if !flowering, setting == .garden, fernBudget > 0, let fern = props.ferns.first, roll < 0.3 {
            prototype = fern
            height = radius * 1.4
            fernBudget -= 1
        } else if !flowering, setting == .garden, bushBudget > 0, !props.bushes.isEmpty, roll < 0.55 {
            prototype = props.bushes[Int.random(in: 0..<props.bushes.count, using: &rng)]
            height = radius * 1.6
            bushBudget -= 1
        } else if !flowering, !props.tufts.isEmpty, roll < (setting == .planter ? 0.6 : 0.75) {
            prototype = props.tufts[Int.random(in: 0..<props.tufts.count, using: &rng)]
            height = radius * Float.random(in: 2.0...2.8, using: &rng)
        }
        if let prototype {
            let instance = prototype.clone()
            instance.simdTransform = Transform3D.place(position: position, yaw: yaw, scale: height)
            chunk.foliage.addChildNode(instance)
        } else {
            let cell = flowering ? (Float.random(in: 0...1, using: &rng) < 0.7 ? 2 : 3)
                                 : Int.random(in: 0...1, using: &rng)
            chunk.leafCards.addLeafCards(base: position, radius: radius, height: height, cell: cell,
                                         material: palette.leafCards, using: &rng)
        }
        chunk.blockers.addSphere(radius: max(radius, height * 0.5) * 0.8, center: position + SIMD3<Float>(0, height * 0.5, 0))
        vegetation.append(SIMD4<Float>(position, 0.4))
        return true
    }

    /// A loaded tree or tall palm, drawn as an instance with its own LOD (see
    /// `LODLibrary`). Trunk collider for cars, crown blocker for the camera.
    @discardableResult
    private func addTreeInstance(_ prototype: SCNNode, at position: SIMD3<Float>, height: Float, trunk: Float,
                                 crown: Float) -> Bool {
        guard zones.allows(.palm, at: position, radius: 0.3) else { return false }
        let instance = prototype.clone()
        instance.simdTransform = Transform3D.place(position: position,
                                                   yaw: Float.random(in: 0..<(2 * Float.pi), using: &rng),
                                                   scale: height)
        heroNodes.append(instance)
        vegetation.append(SIMD4<Float>(position, 1))
        let chunk = self.chunk(at: position)
        chunk.poles.addCylinder(radius: trunk, height: height * 0.8, base: position)
        chunk.blockers.addSphere(radius: crown, center: position + SIMD3<Float>(0, height * 0.8, 0))
        return true
    }

    /// A static model placed into the chunk's batched geometry (merged by material, with LODs).
    private func placeStatic(_ prototype: SCNNode, at position: SIMD3<Float>, yaw: Float, scale: Float = 1) {
        let instance = prototype.clone()
        instance.simdTransform = Transform3D.place(position: position, yaw: yaw, scale: scale)
        chunk(at: position).content.addChildNode(instance)
    }

    /// World-space footprint of a placed prototype (for colliders and exclusions).
    private func footprint(of prototype: SCNNode, scale: Float) -> SIMD3<Float> {
        var bounds = AxisBounds()
        prototype.enumerateHierarchy { node, _ in
            guard let geometry = node.geometry else { return }
            let (boxMin, boxMax) = geometry.boundingBox
            let a = SIMD3<Float>(boxMin), b = SIMD3<Float>(boxMax)
            for corner in 0..<8 {
                let local = SIMD3<Float>(corner & 1 == 0 ? a.x : b.x, corner & 2 == 0 ? a.y : b.y, corner & 4 == 0 ? a.z : b.z)
                bounds.include(node.simdConvertPosition(local, to: prototype))
            }
        }
        return bounds.size * scale
    }

    private func addStreetLamp(at base: SIMD3<Float>, facing: SIMD3<Float>) {
        let chunk = self.chunk(at: base)
        let builder = chunk.builder
        builder.addTube(path: [base, base + SIMD3<Float>(0, 6, 0)], radii: [0.12, 0.08], sides: 6,
                        material: palette.lampPost)
        let armEnd = base + SIMD3<Float>(0, 6, 0) + facing * 1.4
        builder.addBox(base: base + SIMD3<Float>(0, 5.9, 0) + facing * 0.7, size: SIMD3<Float>(1.4, 0.12, 0.12),
                       yaw: facing.z != 0 ? Float.pi / 2 : 0, side: palette.lampPost)
        builder.withAtlasUV(palette.lampUV) {
            builder.addBox(base: armEnd - SIMD3<Float>(0, 0.35, 0), size: SIMD3<Float>(0.6, 0.3, 0.35),
                           side: palette.emissive)
        }
        lampHeads.append(armEnd - SIMD3<Float>(0, 0.3, 0))
        chunk.poles.addCylinder(radius: 0.15, height: 6, base: base)
    }

    private func randomNeonUV() -> SIMD2<Float> {
        palette.neonUV(Int.random(in: 0..<MaterialPalette.neonColorCount, using: &rng))
    }

    private func randomAwningUV() -> SIMD2<Float> {
        palette.awningUV(Int.random(in: 0..<MaterialPalette.awningColorCount, using: &rng))
    }

    /// Manhole covers on the road centre lines, one every other block, so wet
    /// streets have something to catch the light.
    private func placeManholes() {
        guard !props.manholeCovers.isEmpty else { return }
        let thickness = props.manholeCovers.map { footprint(of: $0, scale: 1).y }.max() ?? 0.02
        var k = 0
        for line in roadLines where abs(line) <= cityEdge + spec.roadWidth {
            for block in -spec.gridRadius...spec.gridRadius where abs(block + k) % 2 == 0 {
                let along = Float(block) * pitch + 6.5
                for alongX in [false, true] {
                    let position = alongX ? SIMD3<Float>(along, -thickness * 0.55, line)
                                          : SIMD3<Float>(line, -thickness * 0.55, along)
                    let count = props.manholeCovers.count
                    let pick = ((k + block + (alongX ? 1 : 0)) % count + count) % count     // block can be negative
                    let cover = props.manholeCovers[pick]
                    placeStatic(cover, at: position, yaw: Float.random(in: 0..<6.28, using: &rng))
                }
            }
            k += 1
        }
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
            chunk.ground.addBox(base: boardwalk, size: SIMD3<Float>(boardwalkWidth, 0.3, z1 - z),
                                side: palette.boardwalk, top: palette.boardwalk)
            chunk.addCollider(size: SIMD3<Float>(boardwalkWidth, 0.3, z1 - z), center: boardwalk + SIMD3<Float>(0, 0.15, 0))
            // Sand from the boardwalk to just past the shoreline.
            let sandStart = boardwalkStart + boardwalkWidth
            let sand = SIMD3<Float>((sandStart + shoreX + 4) / 2, 0.01, midZ)
            self.chunk(at: sand).ground.addFlatRect(center: sand, width: shoreX + 4 - sandStart, length: z1 - z,
                                                    material: palette.sand)
            // Grass verge between Ocean Drive and the boardwalk.
            let verge = SIMD3<Float>(beachStart + 0.25, 0.012, midZ)
            self.chunk(at: verge).ground.addFlatRect(center: verge, width: 0.5, length: z1 - z, material: palette.grass)
            // Invisible sea wall at the waterline.
            let wall = SIMD3<Float>(shoreX + 1, 3, midZ)
            self.chunk(at: wall).addCollider(size: SIMD3<Float>(2, 6, z1 - z), center: wall)
            z = z1
        }

        let sandMin = boardwalkStart + boardwalkWidth + 2
        let sandEnd = shoreX - 12

        // Jason's stilt house on the sand, facing the city.
        if let house = props.house {
            let site = SIMD3<Float>(sandMin + 13, 0.01, 52)
            let yaw = -Float.pi / 2
            placeStatic(house, at: site, yaw: yaw)
            let extent = footprint(of: house, scale: 1)
            let size = SIMD3<Float>(extent.z, extent.y, extent.x)      // rotated a quarter turn
            chunk(at: site).addCollider(size: SIMD3<Float>(size.x * 0.85, size.y * 0.9, size.z * 0.85),
                                        center: site + SIMD3<Float>(0, size.y * 0.45, 0))
            zones.addExclusion(center: site, size: SIMD2<Float>(size.x + 3, size.z + 3))
        }
        // Rock piles at the waterline.
        if let rocks = props.rocks {
            for (k, z) in [Float(-70), 20, 140].enumerated() {
                let site = SIMD3<Float>(shoreX - 4 - Float(k), -0.15, z)
                let size = Float.random(in: 6...8, using: &rng)
                placeStatic(rocks, at: site, yaw: Float.random(in: 0..<6.28, using: &rng), scale: size)
                let extent = footprint(of: rocks, scale: size)
                chunk(at: site).addCollider(size: SIMD3<Float>(extent.x * 0.7, extent.y, extent.z * 0.7),
                                            center: site + SIMD3<Float>(0, extent.y / 2, 0))
                zones.addExclusion(center: site, size: SIMD2<Float>(extent.x + 2, extent.z + 2))
            }
        }
        // Palms (never shrubs) grow on the sand.
        zones.addParcel(center: SIMD3<Float>((sandMin + sandEnd) / 2, 0, 0),
                        size: SIMD2<Float>(sandEnd - sandMin + 1, 2 * half - 14), palms: true, shrubs: false)
        // Modelled palms in loose groups along the sand (no generated card palms).
        if !props.palms.isEmpty {
            for _ in 0..<14 {
                let p = SIMD3<Float>(Float.random(in: sandMin...sandEnd, using: &rng), 0.01,
                                     Float.random(in: (-half + 8)...(half - 8), using: &rng))
                let palm = props.palms[Int.random(in: 0..<props.palms.count, using: &rng)]
                addTreeInstance(palm, at: p, height: Float.random(in: 9...13, using: &rng), trunk: 0.22, crown: 2.4)
            }
        }
        // Tall slender palms round the house and along the boardwalk.
        if !props.palms.isEmpty {
            for _ in 0..<12 {
                let p = SIMD3<Float>(Float.random(in: sandMin...sandEnd, using: &rng), 0.01,
                                     Float.random(in: 0...110, using: &rng))
                addTreeInstance(props.palms[Int.random(in: 0..<props.palms.count, using: &rng)], at: p,
                                height: Float.random(in: 10...14, using: &rng), trunk: 0.2, crown: 2.6)
            }
        }
        for _ in 0..<18 {
            let p = SIMD3<Float>(Float.random(in: (sandMin + 6)...(shoreX - 6), using: &rng), 0.01,
                                 Float.random(in: (-half + 10)...(half - 10), using: &rng))
            let builder = chunk(at: p).builder
            builder.addTube(path: [p, p + SIMD3<Float>(0, 2.3, 0)], radii: [0.04, 0.04], sides: 5, material: palette.trim)
            builder.withAtlasUV(randomAwningUV()) {
                builder.addCone(base: p + SIMD3<Float>(0, 2.0, 0), radius: 1.5, height: 0.5, sides: 8,
                                material: palette.awnings)
            }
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
        builder.withAtlasUV(randomNeonUV()) {
            builder.addBox(base: base + SIMD3<Float>(0, 4.4, 0), size: SIMD3<Float>(3.2, 0.25, 3.2), side: palette.emissive)
        }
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
                chunk(at: center).ground.addFlatRect(center: center, width: x1 - x, length: z1 - z,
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
            // Steel portal frames down both long walls, a parapet, roller doors and door lamps.
            var z = -size.z / 2 + 2.5
            while z < size.z / 2 - 1 {
                for sx: Float in [-1, 1] {
                    yard.builder.addBox(base: base + SIMD3<Float>(sx * (size.x / 2 + 0.12), 0, z),
                                        size: SIMD3<Float>(0.24, size.y, 0.4), side: palette.metalPlate)
                }
                z += 5
            }
            yard.builder.addBox(base: base + SIMD3<Float>(0, size.y, 0), size: SIMD3<Float>(size.x + 0.5, 0.45, size.z + 0.5),
                                side: palette.metalPlate)
            for dz: Float in [-0.22, 0.22] {
                let door = base + SIMD3<Float>(size.x / 2 + 0.06, 0, dz * size.z)
                yard.builder.addBox(base: door, size: SIMD3<Float>(0.12, 5, 7), side: palette.rustyMetal[1])
                let lamp = door + SIMD3<Float>(0.35, 5.6, 0)
                yard.builder.withAtlasUV(palette.lampUV) {
                    yard.builder.addBox(base: lamp, size: SIMD3<Float>(0.5, 0.25, 0.9), side: palette.emissive)
                }
                lampHeads.append(lamp)
            }
            yard.addCollider(size: size, center: base + SIMD3<Float>(0, size.y / 2, 0))
        }

        // Guard tower in the middle of the yard.
        let towerSite = SIMD3<Float>(-172, 0.01, 0)
        if let tower = props.tower {
            placeStatic(tower, at: towerSite, yaw: 0.4)
            let extent = footprint(of: tower, scale: 1)
            chunk(at: towerSite).addCollider(size: SIMD3<Float>(extent.x * 0.75, extent.y, extent.z * 0.75),
                                             center: towerSite + SIMD3<Float>(0, extent.y / 2, 0))
        }

        let containerSize = SIMD3<Float>(2.44, 2.59, 6.06)
        var cx = -190 as Float
        while cx < yardEnd - 6 {
            var cz = -185 as Float
            while cz < 185 {
                let insideWarehouse = warehouses.contains { base, size in
                    abs(cx - base.x) < size.x / 2 + 3 && abs(cz - base.z) < size.z / 2 + 5
                }
                let nearTower = props.tower != nil && abs(cx - towerSite.x) < 7 && abs(cz - towerSite.z) < 8
                if !insideWarehouse, !nearTower, Float.random(in: 0...1, using: &rng) < 0.7 {
                    let stack = Int.random(in: 1...3, using: &rng)
                    let base = SIMD3<Float>(cx, 0, cz)
                    let yard = self.chunk(at: base)
                    for level in 0..<stack {
                        addContainer(yard.builder, base: base + SIMD3<Float>(0, Float(level) * containerSize.y, 0),
                                     size: containerSize,
                                     shell: palette.rustyMetal[Int.random(in: 0..<palette.rustyMetal.count, using: &rng)],
                                     doorsNorth: Float.random(in: 0...1, using: &rng) < 0.5)
                    }
                    let height = Float(stack) * containerSize.y
                    covers.append(CoverPoint(center: base, radius: min(containerSize.x, containerSize.z) / 2 + 0.2,
                                             height: height))
                    yard.addCollider(size: SIMD3<Float>(containerSize.x, height, containerSize.z),
                                     center: base + SIMD3<Float>(0, height / 2, 0))
                }
                cz += 9
            }
            cx += 6
        }

        // Floodlight masts down the middle aisle (lit after dark; the nearest
        // light the player through `NightLightRig`).
        for mz: Float in [-160, -60, 40, 140] {
            let foot = SIMD3<Float>(-181, 0, mz)
            let yard = self.chunk(at: foot)
            yard.builder.addTube(path: [foot, foot + SIMD3<Float>(0, 14, 0)], radii: [0.3, 0.16], sides: 8,
                                 material: palette.lampPost)
            yard.builder.addBox(base: foot + SIMD3<Float>(0, 13.6, 0), size: SIMD3<Float>(2.6, 0.12, 0.3),
                                side: palette.lampPost)
            yard.builder.withAtlasUV(palette.lampUV) {
                for dx: Float in [-0.9, 0, 0.9] {
                    yard.builder.addBox(base: foot + SIMD3<Float>(dx, 13.1, 0.2), size: SIMD3<Float>(0.7, 0.45, 0.35),
                                        side: palette.emissive)
                }
            }
            lampHeads.append(foot + SIMD3<Float>(0, 13.2, 0))
            yard.poles.addCylinder(radius: 0.3, height: 14, base: foot)
        }
    }

    /// A 20 ft shipping container: corrugated sides (raised ribs), corner posts,
    /// top rails and door lock bars on one end, instead of a plain box.
    private func addContainer(_ builder: MeshBuilder, base: SIMD3<Float>, size: SIMD3<Float>, shell: SCNMaterial,
                              doorsNorth: Bool) {
        let rib: Float = 0.04
        builder.addBox(base: base + SIMD3<Float>(0, 0.02, 0), size: SIMD3<Float>(size.x - 2 * rib, size.y - 0.04, size.z - 0.1),
                       side: shell)
        // Corrugation along both long sides.
        let ribs = 9
        let pitch = (size.z - 0.6) / Float(ribs)
        for sx: Float in [-1, 1] {
            for k in 0..<ribs {
                let z = -size.z / 2 + 0.3 + pitch * (Float(k) + 0.5)
                builder.addBox(base: base + SIMD3<Float>(sx * (size.x / 2 - rib / 2), 0.14, z),
                               size: SIMD3<Float>(rib, size.y - 0.28, pitch * 0.42), side: shell)
            }
        }
        // Corner posts and top rails (bare steel).
        for sx: Float in [-1, 1] {
            for sz: Float in [-1, 1] {
                builder.addBox(base: base + SIMD3<Float>(sx * (size.x / 2 - 0.07), 0, sz * (size.z / 2 - 0.07)),
                               size: SIMD3<Float>(0.15, size.y, 0.15), side: palette.metalPlate)
            }
            builder.addBox(base: base + SIMD3<Float>(sx * (size.x / 2 - 0.06), size.y - 0.14, 0),
                           size: SIMD3<Float>(0.13, 0.14, size.z), side: palette.metalPlate)
        }
        // Doors: four vertical lock bars.
        let end: Float = doorsNorth ? 1 : -1
        for bx: Float in [-0.78, -0.3, 0.3, 0.78] {
            builder.addBox(base: base + SIMD3<Float>(bx * size.x / 2, 0.2, end * (size.z / 2 - 0.02)),
                           size: SIMD3<Float>(0.05, size.y - 0.4, 0.05), side: palette.metalPlate)
        }
    }

    /// Palm boulevards north and south of the grid: a raised grass verge (in
    /// 40 m pieces so each sits in its own chunk) carrying the palms and shrubs,
    /// plus striped parking bays on the asphalt beyond.
    private func buildOuterBoulevards() {
        let start = cityEdge + spec.roadWidth + 2
        let vergeWidth: Float = 2.6
        let vergeEnd = cityEdge + 2
        for sign: Float in [-1, 1] {
            var x0 = -vergeEnd
            while x0 < vergeEnd - 0.01 {
                let x1 = min(x0 + 40, vergeEnd)
                let piece = SIMD3<Float>((x0 + x1) / 2, 0, sign * start)
                let chunk = self.chunk(at: piece)
                chunk.ground.addBox(base: piece, size: SIMD3<Float>(x1 - x0, curb, vergeWidth),
                                    side: palette.sidewalk, top: palette.grass)
                chunk.addCollider(size: SIMD3<Float>(x1 - x0, curb, vergeWidth), center: piece + SIMD3<Float>(0, curb / 2, 0))
                x0 = x1
            }
            zones.addParcel(center: SIMD3<Float>(0, 0, sign * start), size: SIMD2<Float>(2 * vergeEnd, vergeWidth - 0.2),
                            palms: true, shrubs: true)

            var x = -cityEdge
            while x <= cityEdge {
                addPalm(at: SIMD3<Float>(x, curb, sign * start), height: Float.random(in: 8...12, using: &rng), hero: false)
                addShrub(at: SIMD3<Float>(x + 4, curb, sign * start), radius: 0.8,
                         flowering: Float.random(in: 0...1, using: &rng) < 0.4, setting: .garden)
                x += 9
            }
            // Parking bays.
            var px = -cityEdge + 6
            while px < cityEdge - 6 {
                let stripe = SIMD3<Float>(px, 0.015, sign * (start + 14))
                let ground = chunk(at: stripe).ground
                ground.withAtlasUV(palette.paintWhiteUV) {
                    ground.addFlatRect(center: stripe, width: 0.12, length: 5, material: palette.paint)
                }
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
                           blockPitch: pitch, blockGridRadius: spec.gridRadius,
                           sidewalkPath: walkLine, curbHeight: curb,
                           beachStart: beachStart, shoreX: shoreX, worldHalf: half)
    }

    /// Rotates a local offset by `yaw` using the same axes as `MeshBuilder.addBox`.
    private func rotate(_ local: SIMD3<Float>, _ yaw: Float) -> SIMD3<Float> {
        let c = cos(yaw), s = sin(yaw)
        return SIMD3<Float>(c * local.x + s * local.z, local.y, -s * local.x + c * local.z)
    }
}
