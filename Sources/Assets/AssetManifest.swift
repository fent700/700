import Foundation
import simd

// MARK: - Asset manifest
//
// Which files the game loads. Paths are relative to Resources/Models or
// Resources/Textures (both are folder references, so subfolders are kept in the
// app bundle). Anything missing falls back to placeholders and is reported in
// the Xcode console as "[Assets] ...".
//
// Runtime model formats: .usdz .usd .usda .usdc .scn .obj .ply .stl
// (.glb / .gltf / .fbx must be converted first, see README → "Assets").

/// A PBR texture set in one folder under Resources/Textures. Maps are detected
/// by filename (`*_diff_*`, `*_nor_gl_*`, `*_rough_*`, `*_metal_*`, `*_ao_*`, `*_arm_*`).
struct TextureSetSpec {
    var folder: String
    var albedo: String? = nil
    var normal: String? = nil
    var roughness: String? = nil
    var metalness: String? = nil
    var ambientOcclusion: String? = nil
    var tilesPerMeter: Float = 0.25
}

/// Which texture folder dresses which kind of surface.
struct SurfaceTextures {
    var asphalt = "asphalt_02"
    var roadDamaged = "road_damaged_2"
    var sidewalk = "concrete_pavement"
    var plaza = "concrete_pavement_03"
    var concrete = "brushed_concrete_04"
    var plaster = "plaster_stone_wall_02"
    var plasterDamaged = "damaged_plaster"
    var metalPlate = "metal_plate"
    var rustyMetal = "rusty_metal_04"
    var bark = "eucalyptus_bark"
    var wood = "raw_wooden_floor_01"
    /// Mossy wet stone (from Stone_Oxy_Moss_Water_01): sphere bollards round the plaza.
    var mossStone = "stone_moss_water"
}

struct CharacterAssetSpec {
    var modelFile: String
    /// One animation per file. If `idleAnimationFile` is nil, the animation
    /// embedded in `modelFile` is used as idle.
    var idleAnimationFile: String? = nil
    var walkAnimationFile: String? = nil
    var jogAnimationFile: String? = nil
    var sprintAnimationFile: String? = nil
    var height: Float = 1.8
    var yawOffsetDegrees: Float = 0
    /// Ground speed (m/s) each clip was authored at; playback scales from these.
    var walkClipSpeed: Float = 1.6
    var jogClipSpeed: Float = 3.4
    var sprintClipSpeed: Float = 5.5
    /// Meshes whose material names contain any of these are hidden (Lucia's
    /// model carries a gun in her hand; the separate Glock is used instead).
    var hiddenMaterialKeywords: [String] = []
}

/// Hand-held props, equipped from the HUD's weapon button.
struct WeaponAssetSpec {
    var pistolFile: String? = "weapons/glock_9mm.usdz"
    var knifeFile: String? = "weapons/tactical_knife.usdz"
}

/// Extra models dressed around the city (all optional: anything missing is skipped).
struct CityPropsSpec {
    /// Alpha-card grass / shrub tufts (one file, several bushes): planter strips.
    var tuftsFile: String? = "vegetation/bush_tufts.usdz"
    /// Fern bush: parks and plaza planters.
    var fernFile: String? = "vegetation/bush_fern.usdz"
    /// Pack with `Bush2/3_Baked` and `Tree1/2/3_Baked` nodes: parks.
    var treesAndBushesFile: String? = "vegetation/trees_and_bushes.usdz"
    /// A field of `M_Palm_P2_n` palms; a few become variants for the beach and parks.
    var tallPalmFile: String? = "vegetation/palm_tall.usdz"
    /// Rock pile (decimated offline to ~22k triangles): beach and parks.
    var rocksFile: String? = "props/rocks/rocks_davia.obj"
    /// Manhole covers and a drain grate: roads.
    var manholesFile: String? = "props/manholes.usdz"
    /// Jason's stilt house: on the beach.
    var houseFile: String? = "city/landmarks/jasons_house.usdz"
    /// Guard tower: the industrial yard.
    var towerFile: String? = "city/landmarks/guard_tower.usdz"
}

struct VehicleAssetSpec {
    var displayName: String
    var modelFile: String
    /// Physics tuning preset (engine, grip, suspension...).
    var handling: VehicleSpec
    /// Exact wheel node names (FL, FR, RL, RR). nil = find the wheels geometrically.
    var wheelNodeNames: [String]? = nil
    /// Real-world length in metres; the model is scaled to match.
    var length: Float = 4.4
    /// Extra rotation so the car's nose points to +Z.
    var yawOffsetDegrees: Float = 0
    var spawnPosition: SIMD3<Float>
    var spawnYawDegrees: Float = 0
}

/// A file holding many buildings as one mesh, cut into pieces at load time.
struct CityKitSpec {
    enum Role {
        /// Detailed one-off buildings, one per block around the plaza.
        case landmark
        /// Regular buildings used to fill lots.
        case building
    }

    var file: String
    var role: Role
    /// Merge loose fragments whose footprints overlap (kits converted from STL).
    var clusterFragments = false
    /// Rotate each piece so its footprint is axis-aligned (OSM maps on diagonal streets).
    var alignFootprints = false
    /// Drop pieces shorter than this fraction of the kit's height.
    var minHeightFraction: Float = 0.05
    var maxPieces = 400
}

struct CityAssetSpec {
    var kits: [CityKitSpec]
    /// Detailed palm used around the plaza (others are generated low-poly palms).
    var heroPalmFile: String? = nil
    /// Blocks from the centre in each direction.
    var gridRadius = 3
    var blockSize: Float = 30
    var roadWidth: Float = 10
    var sidewalkWidth: Float = 3
    var sidewalkHeight: Float = 0.15
    /// Distance between street palms.
    var palmSpacing: Float = 9
    /// Side of each batched chunk in metres (bigger = fewer draw calls, coarser culling).
    var chunkSize: Float = 80
    var beach = true
    var industrialYard = true
    var seed: UInt64 = 6
    var props = CityPropsSpec()
}

struct AssetManifest {
    var character: CharacterAssetSpec?
    var weapons = WeaponAssetSpec()
    var vehicles: [VehicleAssetSpec]
    var city: CityAssetSpec?
    var surfaces = SurfaceTextures()
    /// Apply a texture set to every loaded material with this name.
    var materialOverrides: [String: TextureSetSpec] = [:]
    /// Pedestrians: decimated, auto-rigged characters from tools/pedprep (+ a .jpg atlas each).
    var pedestrians: [String] = [
        "peds/lucia_caminos.gdaped", "peds/jason_duval.gdaped", "peds/egypt_resident.gdaped",
        "peds/lucia_prison.gdaped", "peds/egypt_commander.gdaped", "peds/egypt_slave.gdaped",
        "peds/egypt_king.gdaped", "peds/egypt_warrior.gdaped",
    ]

    static let current = AssetManifest(
        // Lucia: skinned (215 joints) but no clips, so `CharacterRig` animates her
        // procedurally. Add walk / jog / sprint clip files here to use clips instead.
        character: CharacterAssetSpec(modelFile: "character/lucia.usdz", height: 1.68,
                                      hiddenMaterialKeywords: ["weapon"]),
        vehicles: [
            VehicleAssetSpec(displayName: "Huracán EVO Spyder",
                             modelFile: "vehicles/huracan_evo_spyder.usdz",
                             handling: .supercar, length: 4.52,
                             yawOffsetDegrees: 90,              // nose points along -X in the file
                             spawnPosition: SIMD3<Float>(16.1, 0, 6), spawnYawDegrees: 180),
            VehicleAssetSpec(displayName: "Sports Car",
                             modelFile: "vehicles/sports_car.usdz",
                             handling: .sports, length: 4.7,
                             spawnPosition: SIMD3<Float>(16.1, 0, -8), spawnYawDegrees: 180),
            VehicleAssetSpec(displayName: "GT Classic",
                             modelFile: "vehicles/porsche_gt_stylized.usdz",
                             handling: .sports, length: 4.2,
                             spawnPosition: SIMD3<Float>(-16.1, 0, 6), spawnYawDegrees: 0),
            VehicleAssetSpec(displayName: "Land Explorer",
                             modelFile: "vehicles/land_explorer.usdz",
                             handling: .offroad, length: 4.85,
                             spawnPosition: SIMD3<Float>(-16.1, 0, -8), spawnYawDegrees: 0),
            VehicleAssetSpec(displayName: "VCPD Buffalo STX",
                             modelFile: "vehicles/vcpd_buffalo_stx.usdz",
                             handling: .sports, length: 5.1,
                             spawnPosition: SIMD3<Float>(16.1, 0, -1), spawnYawDegrees: 180)
        ],
        city: CityAssetSpec(
            kits: [
                CityKitSpec(file: "city/kits/build_a_city.usdz", role: .landmark,
                            clusterFragments: true, minHeightFraction: 0.15, maxPieces: 24),
                CityKitSpec(file: "city/kits/osm_district.usdz", role: .building,
                            alignFootprints: true, minHeightFraction: 0.04, maxPieces: 400)
            ],
            heroPalmFile: "vegetation/palm_tree.usdz"
        )
    )
}
