import Foundation
import SceneKit
import UIKit
import simd

enum LocomotionClip: String, CaseIterable {
    case idle
    case walk
    case jog
    case sprint

    /// Dense index (0 … 3) for allocation-free per-clip arrays.
    var index: Int {
        switch self {
        case .idle: return 0
        case .walk: return 1
        case .jog: return 2
        case .sprint: return 3
        }
    }
}

/// A rigged character ready to drop into the scene.
final class CharacterAsset {
    /// Feet at y = 0, centred on the origin, facing +Z, scaled to the manifest height.
    let node: SCNNode
    /// Animation players already attached under `node`, grouped by clip.
    let clips: [LocomotionClip: [SCNAnimationPlayer]]
    /// Ground speed (m/s) each clip was authored at.
    let walkClipSpeed: Float
    let jogClipSpeed: Float
    let sprintClipSpeed: Float
    /// Procedural skeleton animation, when the model has no locomotion clips.
    let rig: CharacterRig?

    init(node: SCNNode, clips: [LocomotionClip: [SCNAnimationPlayer]], walkClipSpeed: Float, jogClipSpeed: Float,
         sprintClipSpeed: Float, rig: CharacterRig? = nil) {
        self.node = node
        self.clips = clips
        self.rig = rig
        self.walkClipSpeed = walkClipSpeed
        self.jogClipSpeed = jogClipSpeed
        self.sprintClipSpeed = sprintClipSpeed
    }
}

/// A car model split into a chassis and four wheel meshes.
final class VehicleModelAsset {
    struct Wheel {
        /// Wheel geometry centred on its own origin, oriented like the chassis.
        let mesh: SCNNode
        /// Wheel centre in chassis space.
        let center: SIMD3<Float>
    }

    /// Chassis visuals, centred so the body's bounding box centre is the origin; faces +Z.
    let body: SCNNode
    /// Front-left, front-right, rear-left, rear-right. Empty if wheels couldn't be found
    /// (the controller then uses placeholder wheels).
    let wheels: [Wheel]
    let wheelRadius: Float
    /// Size of the body (without wheels): width, height, length.
    let bodyExtents: SIMD3<Float>

    init(body: SCNNode, wheels: [Wheel], wheelRadius: Float, bodyExtents: SIMD3<Float>) {
        self.body = body
        self.wheels = wheels
        self.wheelRadius = wheelRadius
        self.bodyExtents = bodyExtents
    }
}

/// The batched city.
final class CityAsset {
    /// One node per chunk: merged shadow-casting geometry plus a flat ground layer.
    let chunks: [SCNNode]
    /// Static colliders: per chunk, structures (buildings, slabs), poles (palm
    /// trunks, lamps) and camera-only blockers (shrubs, palm crowns).
    let colliders: [SCNNode]
    /// Unbatched showpieces (the detailed palm models), switched by LODSystem.
    let heroNodes: [SCNNode]
    /// Visual ocean plane beyond the beach (no collision).
    let ocean: SCNNode?
    /// Shared water material; `GameWorld` scrolls its normal map.
    let water: SCNMaterial?
    /// Approximate draw calls (one per material per chunk, plus hero nodes).
    let drawCallEstimate: Int
    let triangleCount: Int
    /// Mid / far meshes for each chunk's merged geometry (empty if LOD is off).
    let chunkLODs: [ChunkLOD]
    /// Road graph for traffic, pedestrians and the minimap.
    let roads: RoadNetwork?
    /// Street-lamp heads (world space), for the wet-road reflection streaks.
    let lampHeads: [SIMD3<Float>]
    /// Crates, barriers, dumpsters and container stacks (police cover).
    let coverPoints: [CoverPoint]
    /// Trees / palms (w 1) and shrubs (w 0.4), for the daytime pollen and leaves.
    let vegetationPoints: [SIMD4<Float>]

    init(chunks: [SCNNode], colliders: [SCNNode], heroNodes: [SCNNode], ocean: SCNNode?, water: SCNMaterial?,
         drawCallEstimate: Int, triangleCount: Int, chunkLODs: [ChunkLOD] = [], roads: RoadNetwork? = nil,
         lampHeads: [SIMD3<Float>] = [], coverPoints: [CoverPoint] = [], vegetationPoints: [SIMD4<Float>] = []) {
        self.lampHeads = lampHeads
        self.coverPoints = coverPoints
        self.vegetationPoints = vegetationPoints
        self.chunkLODs = chunkLODs
        self.roads = roads
        self.chunks = chunks
        self.colliders = colliders
        self.heroNodes = heroNodes
        self.ocean = ocean
        self.water = water
        self.drawCallEstimate = drawCallEstimate
        self.triangleCount = triangleCount
    }
}

/// A car ready to spawn: tuned handling, split model, spawn point.
final class LoadedVehicle {
    let spec: VehicleSpec
    let model: VehicleModelAsset
    let spawnPosition: SIMD3<Float>
    let spawnYaw: Float

    init(spec: VehicleSpec, model: VehicleModelAsset, spawnPosition: SIMD3<Float>, spawnYaw: Float) {
        self.spec = spec
        self.model = model
        self.spawnPosition = spawnPosition
        self.spawnYaw = spawnYaw
    }
}

/// Everything `AssetLoader` produced. Any field may be nil/empty if its files
/// were missing; the game then uses placeholders for that part.
///
/// `@unchecked Sendable`: built on a background task, then handed to the main
/// thread once and never touched by the loader again.
final class GameAssets: @unchecked Sendable {
    var character: CharacterAsset?
    /// Held props, prepared by `HeldProps` (grip at the origin, pointing +Z).
    var pistol: SCNNode?
    var knife: SCNNode?
    var vehicles: [LoadedVehicle] = []
    /// Pedestrian characters (Models/peds/*.gdaped, see PedModel).
    var peds: [PedModel] = []
    var city: CityAsset?
    /// LOD meshes for cars and hero palms (city chunks carry their own in `city.chunkLODs`).
    var lod: LODLibrary?
    var warnings: [String] = []
}

/// Axis-aligned bounds accumulated in some node's coordinate space.
struct AxisBounds {
    var min = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
    var max = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)

    var isEmpty: Bool { min.x > max.x }
    var size: SIMD3<Float> { isEmpty ? .zero : max - min }
    var center: SIMD3<Float> { isEmpty ? .zero : (min + max) * 0.5 }

    mutating func include(_ point: SIMD3<Float>) {
        min = simd_min(min, point)
        max = simd_max(max, point)
    }

    mutating func formUnion(_ other: AxisBounds) {
        guard !other.isEmpty else { return }
        include(other.min)
        include(other.max)
    }

    /// Bounds of all geometry under `root` (skipping `excluded` subtrees), in `space`'s coordinates.
    static func of(_ root: SCNNode, in space: SCNNode, excluding excluded: Set<ObjectIdentifier> = []) -> AxisBounds {
        var bounds = AxisBounds()
        func visit(_ node: SCNNode) {
            if excluded.contains(ObjectIdentifier(node)) { return }
            if node.geometry != nil {
                let (low, high) = node.boundingBox
                for x in [low.x, high.x] {
                    for y in [low.y, high.y] {
                        for z in [low.z, high.z] {
                            bounds.include(node.simdConvertPosition(SIMD3<Float>(x, y, z), to: space))
                        }
                    }
                }
            }
            for child in node.childNodes { visit(child) }
        }
        visit(root)
        return bounds
    }
}

/// Deterministic RNG (SplitMix64) so the city layout is the same every launch.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}


/// Extra city models, normalised for placement (see `CityPropsSpec`).
/// Vegetation and rocks are unit-sized (height 1, or footprint 1 for rocks) and
/// scaled where they're placed; the house, tower and manholes are in metres.
struct CityProps {
    var tufts: [SCNNode] = []
    var ferns: [SCNNode] = []
    var bushes: [SCNNode] = []
    var trees: [SCNNode] = []
    var palms: [SCNNode] = []
    var rocks: SCNNode?
    var manholeCovers: [SCNNode] = []
    var drainGrate: SCNNode?
    var house: SCNNode?
    var tower: SCNNode?

    var hasFoliage: Bool { !tufts.isEmpty || !ferns.isEmpty || !bushes.isEmpty }
}
