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
    let paintWhite: SCNMaterial
    let paintYellow: SCNMaterial

    // Buildings
    let facades: [SCNMaterial]          // pastel stucco with windows (Miami deco)
    let glassFacades: [SCNMaterial]
    let landmarkFinishes: [SCNMaterial] // tinted plaster for sculpted landmark pieces
    let roof: SCNMaterial
    let trim: SCNMaterial
    let neon: [SCNMaterial]

    // Props & vegetation
    let metalPlate: SCNMaterial
    let rustyMetal: [SCNMaterial]       // container colours
    let bark: SCNMaterial
    let wood: SCNMaterial
    let frond: SCNMaterial
    let shrubs: [SCNMaterial]           // greens + bougainvillea
    let hedge: SCNMaterial
    let lampPost: SCNMaterial
    let lampGlow: SCNMaterial
    let umbrellas: [SCNMaterial]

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
            let lit: Set<Int> = index % 2 == 0 ? [1] : [2, 3]
            let maps = ProceduralTextures.facade(wall: color, trim: UIColor(white: 0.97, alpha: 1),
                                                 litWindows: lit, seed: UInt64(100 + index))
            facadeMaterials.append(MaterialPalette.facadeMaterial(maps, normalSource: plasterSet, metalness: 0))
        }
        facades = facadeMaterials

        glassFacades = [UIColor(red: 0.2, green: 0.42, blue: 0.5, alpha: 1),
                        UIColor(red: 0.45, green: 0.36, blue: 0.28, alpha: 1),
                        UIColor(red: 0.3, green: 0.38, blue: 0.55, alpha: 1)].enumerated().map { item -> SCNMaterial in
            let maps = ProceduralTextures.glassTower(tint: item.element, seed: UInt64(200 + item.offset))
            return MaterialPalette.facadeMaterial(maps, normalSource: nil, metalness: 0.6)
        }

        landmarkFinishes = MaterialPalette.pastels.prefix(6).enumerated().map { item -> SCNMaterial in
            textured(item.offset % 2 == 0 ? surfaces.plaster : surfaces.plasterDamaged, tile: 3,
                     fallback: item.element, tint: item.element)
        }

        neon = [UIColor(red: 1.0, green: 0.2, blue: 0.6, alpha: 1),
                UIColor(red: 0.2, green: 0.95, blue: 1.0, alpha: 1),
                UIColor(red: 0.7, green: 0.35, blue: 1.0, alpha: 1),
                UIColor(red: 1.0, green: 0.65, blue: 0.2, alpha: 1)].map { color -> SCNMaterial in
            let material = PBRMaterialFactory.solid(UIColor(white: 0.05, alpha: 1), roughness: 0.4)
            material.emission.contents = color
            material.emission.intensity = 2.5
            return material
        }

        paintWhite = PBRMaterialFactory.solid(UIColor(white: 0.92, alpha: 1), roughness: 0.6)
        paintYellow = PBRMaterialFactory.solid(UIColor(red: 0.96, green: 0.78, blue: 0.2, alpha: 1), roughness: 0.6)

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

        shrubs = [UIColor(red: 0.2, green: 0.42, blue: 0.14, alpha: 1),
                  UIColor(red: 0.3, green: 0.5, blue: 0.18, alpha: 1),
                  UIColor(red: 0.16, green: 0.34, blue: 0.16, alpha: 1),
                  UIColor(red: 0.85, green: 0.22, blue: 0.55, alpha: 1)].map {
            PBRMaterialFactory.solid($0, roughness: 0.9)
        }
        hedge = PBRMaterialFactory.solid(UIColor(red: 0.2, green: 0.4, blue: 0.15, alpha: 1), roughness: 0.95)

        let glow = PBRMaterialFactory.solid(UIColor(white: 0.9, alpha: 1), roughness: 0.3)
        glow.emission.contents = UIColor(red: 1.0, green: 0.78, blue: 0.5, alpha: 1)
        glow.emission.intensity = 3
        lampGlow = glow

        umbrellas = [UIColor(red: 0.98, green: 0.4, blue: 0.4, alpha: 1),
                     UIColor(red: 0.2, green: 0.75, blue: 0.75, alpha: 1),
                     UIColor(red: 1.0, green: 0.85, blue: 0.3, alpha: 1)].map { color -> SCNMaterial in
            let material = PBRMaterialFactory.solid(color, roughness: 0.7)
            material.isDoubleSided = true
            return material
        }

        // Roads and sidewalks: trilinear mips + high anisotropy so the long
        // grazing view down a street fades detail smoothly instead of shimmering.
        let render = RenderSettings.current
        for material in [asphalt, roadDamaged, sidewalk] {
            MaterialPalette.setFiltering(material, anisotropy: render.roadAnisotropy)
        }
        if render.asphaltShader {
            AsphaltSurfaceShader.apply(to: asphalt, wetness: 0.55)
            AsphaltSurfaceShader.apply(to: roadDamaged, wetness: 0.35)
        }
    }

    // MARK: - Helpers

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

    /// Facade tile is 2 × 2 window bays = 6 m wide × 6.4 m tall; plaster normal tiles every 2.5 m.
    private static func facadeMaterial(_ maps: ProceduralTextures.FacadeMaps, normalSource: LoadedTextureSet?,
                                       metalness: Float) -> SCNMaterial {
        let material = SCNMaterial()
        material.lightingModel = .physicallyBased
        material.diffuse.contents = maps.albedo
        material.emission.contents = maps.emission
        material.emission.intensity = 1.2
        material.roughness.contents = maps.roughness
        material.metalness.contents = NSNumber(value: metalness)
        tile(material, width: 6, height: 6.4)
        if let normal = normalSource?.normal {
            material.normal.contents = normal
            material.normal.intensity = 0.6
            material.normal.contentsTransform = SCNMatrix4MakeScale(1 / 2.5, 1 / 2.5, 1)
        }
        return material
    }
}
