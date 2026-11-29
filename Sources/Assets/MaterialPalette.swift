import Foundation
import SceneKit
import UIKit
import simd

/// Every shared material the city uses, built once by `AssetLoader`.
///
/// Surfaces come from the Poly Haven sets in Resources/Textures (see
/// `SurfaceTextures`); facades, glass, foliage, sand and water are generated.
/// All procedural geometry uses UVs in metres, so each material's
/// `contentsTransform` is simply 1 / tile size. Sharing these instances is what
/// lets `StaticBatcher` collapse a chunk to roughly one draw call per material.
final class MaterialPalette {
    // Ground & paving
    let asphalt: SCNMaterial
    let roadDamaged: SCNMaterial
    let sidewalk: SCNMaterial
    let plaza: SCNMaterial
    let grass: SCNMaterial
    let sand: SCNMaterial
    let boardwalk: SCNMaterial
    let water: SCNMaterial
    /// Road paint atlas (white / yellow); see `paintUV`.
    let paint: SCNMaterial
    let paintAtlas: PaletteAtlas

    // Buildings
    let facades: [SCNMaterial]          // pastel stucco with windows (Miami deco)
    let glassFacades: [SCNMaterial]
    let landmarkFinishes: [SCNMaterial] // tinted plaster for sculpted landmark pieces
    let roof: SCNMaterial
    let trim: SCNMaterial
    /// Neon signs and street-lamp heads in one emissive atlas material (`neonUV`, `lampUV`).
    let emissive: SCNMaterial
    let emissiveAtlas: PaletteAtlas
    static let neonColorCount = 4

    // Props & vegetation
    let metalPlate: SCNMaterial
    let rustyMetal: [SCNMaterial]       // container colours
    let bark: SCNMaterial
    let wood: SCNMaterial
    let frond: SCNMaterial
    /// Alpha-cutout leaf cards (`ProceduralTextures.leafCards`, `FoliageShader`): planter shrubs.
    let leafCards: SCNMaterial
    /// Mossy wet stone (texture set from Stone_Oxy_Moss_Water_01): plaza bollards.
    let mossStone: SCNMaterial
    /// Every shrub, hedge and planter-bed top (`FoliageRow`), one material.
    let foliage: SCNMaterial
    let foliageAtlas: PaletteAtlas
    let lampPost: SCNMaterial
    /// Awnings and beach umbrellas (`awningUV`), double-sided.
    let awnings: SCNMaterial
    let awningAtlas: PaletteAtlas
    static let awningColorCount = 5

    /// Rows of `foliageAtlas`.
    enum FoliageRow: Int, CaseIterable {
        case lush, tropical, olive, blueGreen, bougainvillea, hibiscus, mulch, straw

        static let greens: [FoliageRow] = [.lush, .tropical, .olive, .blueGreen]
        static let flowers: [FoliageRow] = [.bougainvillea, .hibiscus]
    }

    /// Pastel paints used by facades and landmarks.
    static let pastels: [UIColor] = [
        UIColor(red: 0.96, green: 0.66, blue: 0.72, alpha: 1),   // flamingo pink
        UIColor(red: 0.62, green: 0.89, blue: 0.79, alpha: 1),   // mint
        UIColor(red: 1.0, green: 0.79, blue: 0.64, alpha: 1),    // peach
        UIColor(red: 0.56, green: 0.83, blue: 0.91, alpha: 1),   // aqua
        UIColor(red: 0.79, green: 0.71, blue: 0.95, alpha: 1),   // lavender
        UIColor(red: 0.95, green: 0.91, blue: 0.79, alpha: 1),   // cream
        UIColor(red: 0.95, green: 0.95, blue: 0.93, alpha: 1)    // white
    ]

    init(surfaces: SurfaceTextures, load: @escaping (String) -> LoadedTextureSet?) {
        func textured(_ folder: String, tile: Float, fallback: UIColor, roughness: Float = 0.85,
                      tint: UIColor? = nil) -> SCNMaterial {
            let material: SCNMaterial
            if let set = load(folder) {
                material = PBRMaterialFactory.makeMaterial(from: set, surfaceSize: nil)
            } else {
                material = PBRMaterialFactory.solid(fallback, roughness: roughness)
            }
            if let tint { material.multiply.contents = tint }
            MaterialPalette.tile(material, metres: tile)
            return material
        }

        asphalt = textured(surfaces.asphalt, tile: 5, fallback: UIColor(white: 0.25, alpha: 1))
        roadDamaged = textured(surfaces.roadDamaged, tile: 5, fallback: UIColor(white: 0.3, alpha: 1))
        sidewalk = textured(surfaces.sidewalk, tile: 2.5, fallback: UIColor(white: 0.6, alpha: 1))
        plaza = textured(surfaces.plaza, tile: 3, fallback: UIColor(white: 0.7, alpha: 1),
                         tint: UIColor(red: 1.0, green: 0.95, blue: 0.9, alpha: 1))
        boardwalk = textured(surfaces.wood, tile: 2.5, fallback: UIColor(red: 0.6, green: 0.45, blue: 0.3, alpha: 1))
        bark = textured(surfaces.bark, tile: 1.4, fallback: UIColor(red: 0.45, green: 0.36, blue: 0.26, alpha: 1))
        wood = textured(surfaces.wood, tile: 1.5, fallback: UIColor(red: 0.6, green: 0.45, blue: 0.3, alpha: 1))
        metalPlate = textured(surfaces.metalPlate, tile: 1.5, fallback: UIColor(white: 0.5, alpha: 1))
        roof = textured(surfaces.concrete, tile: 3, fallback: UIColor(white: 0.55, alpha: 1),
                        tint: UIColor(white: 0.85, alpha: 1))
        trim = textured(surfaces.plaster, tile: 2, fallback: UIColor(white: 0.95, alpha: 1),
                        tint: UIColor(white: 1.0, alpha: 1))
        lampPost = textured(surfaces.metalPlate, tile: 1, fallback: UIColor(white: 0.2, alpha: 1),
                            tint: UIColor(white: 0.35, alpha: 1))

        let containerTints = [UIColor(red: 0.85, green: 0.3, blue: 0.25, alpha: 1),
                              UIColor(red: 0.25, green: 0.45, blue: 0.75, alpha: 1),
                              UIColor(red: 0.3, green: 0.6, blue: 0.4, alpha: 1),
                              UIColor(red: 0.95, green: 0.6, blue: 0.25, alpha: 1)]
        rustyMetal = containerTints.map {
            textured(surfaces.rustyMetal, tile: 2.5, fallback: UIColor(red: 0.5, green: 0.3, blue: 0.2, alpha: 1), tint: $0)
        }

        // Facades: generated window albedo + emission + roughness, plaster normal detail.
        let plasterSet = load(surfaces.plasterDamaged)
        var facadeMaterials: [SCNMaterial] = []
        for (index, color) in MaterialPalette.pastels.enumerated() {
            let maps = ProceduralTextures.facade(wall: color, trim: UIColor(white: 0.97, alpha: 1),
                                                 litFraction: index % 2 == 0 ? 0.28 : 0.38, seed: UInt64(100 + index))
            let material = MaterialPalette.facadeMaterial(maps, normalSource: plasterSet, metalness: 0)
            NightLights.shared.register(material, day: 0.12, night: 0.85)
            facadeMaterials.append(material)
        }
        facades = facadeMaterials

        glassFacades = [UIColor(red: 0.2, green: 0.42, blue: 0.5, alpha: 1),
                        UIColor(red: 0.45, green: 0.36, blue: 0.28, alpha: 1),
                        UIColor(red: 0.3, green: 0.38, blue: 0.55, alpha: 1)].enumerated().map { item -> SCNMaterial in
            let maps = ProceduralTextures.glassTower(tint: item.element, seed: UInt64(200 + item.offset))
            let material = MaterialPalette.facadeMaterial(maps, normalSource: nil, metalness: 0.6)
            NightLights.shared.register(material, day: 0.1, night: 0.8)
            return material
        }

        landmarkFinishes = MaterialPalette.pastels.prefix(6).enumerated().map { item -> SCNMaterial in
            textured(item.offset % 2 == 0 ? surfaces.plaster : surfaces.plasterDamaged, tile: 3,
                     fallback: item.element, tint: item.element)
        }

        // Neon (rows 0-3, scaled to 2.5 / 3 of the lamp brightness) and lamp heads (row 4).
        let neonScale: Float = 2.5 / 3
        let glowRows: [SIMD3<Float>] = [SIMD3<Float>(1.0, 0.2, 0.6) * neonScale, SIMD3<Float>(0.2, 0.95, 1.0) * neonScale,
                                        SIMD3<Float>(0.7, 0.35, 1.0) * neonScale, SIMD3<Float>(1.0, 0.65, 0.2) * neonScale,
                                        SIMD3<Float>(1.0, 0.78, 0.5)]
        let glowAlbedo: [SIMD3<Float>] = [SIMD3<Float>(repeating: 0.05), SIMD3<Float>(repeating: 0.05),
                                          SIMD3<Float>(repeating: 0.05), SIMD3<Float>(repeating: 0.05),
                                          SIMD3<Float>(repeating: 0.9)]
        emissiveAtlas = PaletteAtlas(glowAlbedo.map { PaletteAtlas.Ramp($0) }, width: 8)
        let glowAtlas = PaletteAtlas(glowRows.map { PaletteAtlas.Ramp($0) }, width: 8)
        let emissiveMaterial = SCNMaterial()
        emissiveMaterial.name = "palette.emissive"
        emissiveMaterial.lightingModel = .physicallyBased
        emissiveAtlas.configure(emissiveMaterial.diffuse)
        glowAtlas.configure(emissiveMaterial.emission)
        emissiveMaterial.emission.intensity = 3
        emissiveMaterial.roughness.contents = NSNumber(value: 0.35)
        emissiveMaterial.metalness.contents = NSNumber(value: 0.0)
        PaletteAtlas.register(emissiveAtlas, for: emissiveMaterial, glowing: true)
        NightLights.shared.register(emissiveMaterial, day: 1.1, night: 3)
        emissive = emissiveMaterial

        paintAtlas = PaletteAtlas([PaletteAtlas.Ramp(SIMD3<Float>(0.92, 0.92, 0.92)),
                                   PaletteAtlas.Ramp(SIMD3<Float>(0.96, 0.78, 0.2))], width: 8)
        paint = MaterialPalette.atlasMaterial(paintAtlas, name: "palette.paint", roughness: 0.6)

        let grassMaterial = SCNMaterial()
        grassMaterial.lightingModel = .physicallyBased
        grassMaterial.diffuse.contents = ProceduralTextures.noise(dark: SIMD3<Float>(0.18, 0.36, 0.1),
                                                                  light: SIMD3<Float>(0.38, 0.6, 0.2), seed: 11)
        grassMaterial.roughness.contents = NSNumber(value: 0.95)
        grassMaterial.metalness.contents = NSNumber(value: 0.0)
        MaterialPalette.tile(grassMaterial, metres: 3)
        grass = grassMaterial

        let sandMaterial = SCNMaterial()
        sandMaterial.lightingModel = .physicallyBased
        sandMaterial.diffuse.contents = ProceduralTextures.noise(dark: SIMD3<Float>(0.82, 0.7, 0.52),
                                                                 light: SIMD3<Float>(0.97, 0.89, 0.72), seed: 12)
        sandMaterial.roughness.contents = NSNumber(value: 1.0)
        sandMaterial.metalness.contents = NSNumber(value: 0.0)
        MaterialPalette.tile(sandMaterial, metres: 2)
        sand = sandMaterial

        let waterMaterial = PBRMaterialFactory.solid(UIColor(red: 0.05, green: 0.42, blue: 0.5, alpha: 1), roughness: 0.05)
        waterMaterial.normal.contents = ProceduralTextures.waterNormal()
        waterMaterial.normal.intensity = 0.7
        MaterialPalette.tile(waterMaterial, metres: 8)
        water = waterMaterial

        let frondMaterial = SCNMaterial()
        frondMaterial.lightingModel = .physicallyBased
        frondMaterial.diffuse.contents = ProceduralTextures.frond()
        frondMaterial.roughness.contents = NSNumber(value: 0.7)
        frondMaterial.metalness.contents = NSNumber(value: 0.0)
        frondMaterial.isDoubleSided = true
        frond = frondMaterial

        // Foliage ramps, dark interior → sunlit tips; greens sit in the same range
        // as the palm frond texture so shrubs and palms read as one planting scheme.
        foliageAtlas = PaletteAtlas([
            PaletteAtlas.Ramp(SIMD3<Float>(0.06, 0.16, 0.05), SIMD3<Float>(0.3, 0.5, 0.15)),    // lush
            PaletteAtlas.Ramp(SIMD3<Float>(0.07, 0.19, 0.06), SIMD3<Float>(0.38, 0.57, 0.17)),  // tropical
            PaletteAtlas.Ramp(SIMD3<Float>(0.11, 0.16, 0.05), SIMD3<Float>(0.44, 0.52, 0.17)),  // olive
            PaletteAtlas.Ramp(SIMD3<Float>(0.04, 0.13, 0.09), SIMD3<Float>(0.2, 0.4, 0.26)),    // blue-green
            PaletteAtlas.Ramp(SIMD3<Float>(0.3, 0.04, 0.16), SIMD3<Float>(0.88, 0.3, 0.6)),     // bougainvillea
            PaletteAtlas.Ramp(SIMD3<Float>(0.32, 0.07, 0.05), SIMD3<Float>(0.92, 0.42, 0.32)),  // hibiscus
            PaletteAtlas.Ramp(SIMD3<Float>(0.09, 0.06, 0.04), SIMD3<Float>(0.2, 0.14, 0.09)),   // mulch
            PaletteAtlas.Ramp(SIMD3<Float>(0.22, 0.2, 0.09), SIMD3<Float>(0.46, 0.43, 0.22))    // straw
        ])
        foliage = MaterialPalette.atlasMaterial(foliageAtlas, name: "palette.foliage", roughness: 0.82)
        let cards = SCNMaterial()
        cards.name = "palette.leafCards"
        cards.diffuse.contents = ProceduralTextures.leafCards()
        cards.diffuse.wrapS = .clamp
        cards.diffuse.wrapT = .clamp
        cards.diffuse.mipFilter = .linear
        FoliageShader.apply(to: cards, cutout: true)
        cards.roughness.contents = NSNumber(value: 0.62)
        leafCards = cards
        mossStone = textured(surfaces.mossStone, tile: 1.1, fallback: UIColor(red: 0.42, green: 0.45, blue: 0.38, alpha: 1),
                             roughness: 0.55)

        awningAtlas = PaletteAtlas([PaletteAtlas.Ramp(SIMD3<Float>(0.98, 0.4, 0.4)),
                                    PaletteAtlas.Ramp(SIMD3<Float>(0.2, 0.75, 0.75)),
                                    PaletteAtlas.Ramp(SIMD3<Float>(1.0, 0.85, 0.3)),
                                    PaletteAtlas.Ramp(SIMD3<Float>(0.62, 0.89, 0.79)),
                                    PaletteAtlas.Ramp(SIMD3<Float>(0.79, 0.71, 0.95))], width: 8)
        awnings = MaterialPalette.atlasMaterial(awningAtlas, name: "palette.awnings", roughness: 0.7)
        awnings.isDoubleSided = true

        // Roads and sidewalks: trilinear mips + high anisotropy so the long
        // grazing view down a street fades detail smoothly instead of shimmering.
        let render = RenderSettings.current
        for material in [asphalt, roadDamaged, sidewalk] {
            MaterialPalette.setFiltering(material, anisotropy: render.roadAnisotropy)
        }
        if render.asphaltShader {
            AsphaltSurfaceShader.apply(to: asphalt, wetness: 0.55)
            AsphaltSurfaceShader.apply(to: roadDamaged, wetness: 0.35)
            // Paving dries faster: damp patches and the odd small puddle.
            AsphaltSurfaceShader.apply(to: sidewalk, wetness: 0.22, puddleScale: 0.16)
            // Lane lines and zebras sit just above the asphalt: same wetness, puddles and
            // streaks, so reflections run continuously over the markings instead of under them.
            AsphaltSurfaceShader.apply(to: paint, wetness: 0.55)
        }
    }

    // MARK: - Atlas UVs

    func foliageUV(_ row: FoliageRow, shade: Float = 0.6) -> SIMD2<Float> {
        foliageAtlas.uv(row: row.rawValue, shade: shade)
    }

    func neonUV(_ index: Int) -> SIMD2<Float> {
        emissiveAtlas.uv(row: index % MaterialPalette.neonColorCount)
    }

    var lampUV: SIMD2<Float> { emissiveAtlas.uv(row: MaterialPalette.neonColorCount) }

    func awningUV(_ index: Int) -> SIMD2<Float> {
        awningAtlas.uv(row: index % MaterialPalette.awningColorCount)
    }

    var paintWhiteUV: SIMD2<Float> { paintAtlas.uv(row: 0) }
    var paintYellowUV: SIMD2<Float> { paintAtlas.uv(row: 1) }

    // MARK: - Helpers

    private static func atlasMaterial(_ atlas: PaletteAtlas, name: String, roughness: Float) -> SCNMaterial {
        let material = SCNMaterial()
        material.name = name
        material.lightingModel = .physicallyBased
        atlas.configure(material.diffuse)
        material.roughness.contents = NSNumber(value: roughness)
        material.metalness.contents = NSNumber(value: 0.0)
        PaletteAtlas.register(atlas, for: material)
        return material
    }

    /// Repeats every texture on `material` once per `metres` of UV (UVs are in metres).
    static func tile(_ material: SCNMaterial, metres: Float) {
        tile(material, width: metres, height: metres)
    }

    static func tile(_ material: SCNMaterial, width: Float, height: Float) {
        let transform = SCNMatrix4MakeScale(1 / max(width, 0.01), 1 / max(height, 0.01), 1)
        for property in [material.diffuse, material.normal, material.roughness, material.metalness,
                         material.ambientOcclusion, material.emission, material.multiply] {
            property.wrapS = .repeat
            property.wrapT = .repeat
            property.contentsTransform = transform
            property.mipFilter = .linear
            property.minificationFilter = .linear
            property.magnificationFilter = .linear
            property.maxAnisotropy = CGFloat(RenderSettings.current.surfaceAnisotropy)
        }
    }

    /// Trilinear (mipmapped) filtering with the given anisotropy on every map.
    static func setFiltering(_ material: SCNMaterial, anisotropy: Float) {
        for property in [material.diffuse, material.normal, material.roughness, material.metalness,
                         material.ambientOcclusion, material.multiply] {
            property.mipFilter = .linear
            property.minificationFilter = .linear
            property.magnificationFilter = .linear
            property.maxAnisotropy = CGFloat(anisotropy)
        }
    }

    /// Facade tile is 4 × 4 window bays = 12 m wide × 12.8 m tall (four floors);
    /// plaster normal tiles every 2.5 m.
    private static func facadeMaterial(_ maps: ProceduralTextures.FacadeMaps, normalSource: LoadedTextureSet?,
                                       metalness: Float) -> SCNMaterial {
        let material = SCNMaterial()
        material.lightingModel = .physicallyBased
        material.diffuse.contents = maps.albedo
        material.emission.contents = maps.emission
        material.emission.intensity = 0.85            // NightLights scales this with the time of day
        material.roughness.contents = maps.roughness
        material.metalness.contents = NSNumber(value: metalness)
        tile(material, width: 12, height: 12.8)
        WindowShader.apply(to: material)
        if let normal = normalSource?.normal {
            material.normal.contents = normal
            material.normal.intensity = 0.6
            material.normal.contentsTransform = SCNMatrix4MakeScale(1 / 2.5, 1 / 2.5, 1)
        }
        return material
    }
}
