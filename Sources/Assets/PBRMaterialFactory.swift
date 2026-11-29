import Foundation
import SceneKit
import UIKit

/// One PBR texture set. Each map is material-property contents: an ETC2
/// `MTLTexture` from a .ktx (see `CompressedTextures`) or a decoded `UIImage`.
struct LoadedTextureSet {
    var albedo: Any?
    var normal: Any?
    var roughness: Any?
    var metalness: Any?
    var ambientOcclusion: Any?
    /// Packed AO / roughness / metalness in R / G / B (Poly Haven "arm").
    var packedARM: Any?
    var tilesPerMeter: Float
}

/// Builds and upgrades `SCNMaterial`s for physically based rendering.
enum PBRMaterialFactory {

    /// Material from a texture set, tiled for a surface `surfaceSize` metres across.
    static func makeMaterial(from set: LoadedTextureSet, surfaceSize: Float?) -> SCNMaterial {
        let material = SCNMaterial()
        apply(set, to: material, surfaceSize: surfaceSize)
        return material
    }

    /// Replaces the material's maps with those in `set`.
    static func apply(_ set: LoadedTextureSet, to material: SCNMaterial, surfaceSize: Float?) {
        material.lightingModel = .physicallyBased
        material.isDoubleSided = false

        if let albedo = set.albedo { material.diffuse.contents = albedo }
        if let normal = set.normal {
            material.normal.contents = normal
            material.normal.intensity = 1
        }

        if let arm = set.packedARM {
            material.ambientOcclusion.contents = arm
            material.ambientOcclusion.textureComponents = .red
            material.roughness.contents = arm
            material.roughness.textureComponents = .green
            material.metalness.contents = arm
            material.metalness.textureComponents = .blue
        }
        if let roughness = set.roughness { material.roughness.contents = roughness }
        if let metalness = set.metalness { material.metalness.contents = metalness }
        if let ao = set.ambientOcclusion { material.ambientOcclusion.contents = ao }

        if !hasTexture(material.roughness) { material.roughness.contents = NSNumber(value: 0.8) }
        if !hasTexture(material.metalness) { material.metalness.contents = NSNumber(value: 0.0) }

        let repeats = surfaceSize.map { $0 * set.tilesPerMeter }
        for property in textureProperties(of: material) {
            configureSampling(property, repeats: repeats)
        }
    }

    /// Makes an imported material render with PBR: keeps any texture maps it
    /// came with, fills sensible scalar defaults for missing roughness/metalness,
    /// and enables mipmapping + anisotropic filtering on every texture.
    static func upgrade(_ material: SCNMaterial) {
        if material.lightingModel != .physicallyBased {
            material.lightingModel = .physicallyBased
        }
        if !hasTexture(material.roughness) && !(material.roughness.contents is NSNumber) {
            material.roughness.contents = NSNumber(value: 0.7)
        }
        if !hasTexture(material.metalness) && !(material.metalness.contents is NSNumber) {
            material.metalness.contents = NSNumber(value: 0.0)
        }
        for property in textureProperties(of: material) where hasTexture(property) {
            configureSampling(property, repeats: nil)
        }
    }

    static func upgradeMaterials(in root: SCNNode) {
        root.enumerateHierarchy { node, _ in
            node.geometry?.materials.forEach(upgrade)
        }
    }

    /// Imported characters often carry roughness 1 (a common exporter default):
    /// fully matte, so neither the sky nor the street lights ever show on skin,
    /// hair or clothes. Caps untextured roughness at a soft sheen.
    static func applyCharacterSheen(in root: SCNNode) {
        root.enumerateHierarchy { node, _ in
            for material in node.geometry?.materials ?? [] where material.lightingModel == .physicallyBased {
                guard !hasTexture(material.roughness) else { continue }
                let name = (material.name ?? "").lowercased()
                let current = (material.roughness.contents as? NSNumber)?.floatValue ?? 1
                let cap: Float = name.contains("eye") ? 0.1 : (name.contains("hair") ? 0.4 : 0.48)
                material.roughness.contents = NSNumber(value: min(current, cap))
            }
        }
    }

    /// A plain PBR material with no textures.
    static func solid(_ color: UIColor, roughness: Float, metalness: Float = 0) -> SCNMaterial {
        let material = SCNMaterial()
        material.lightingModel = .physicallyBased
        material.diffuse.contents = color
        material.roughness.contents = NSNumber(value: roughness)
        material.metalness.contents = NSNumber(value: metalness)
        return material
    }

    // MARK: - Helpers

    static func hasTexture(_ property: SCNMaterialProperty) -> Bool {
        guard let contents = property.contents else { return false }
        return !(contents is NSNumber) && !(contents is UIColor)
    }

    private static func textureProperties(of material: SCNMaterial) -> [SCNMaterialProperty] {
        [material.diffuse, material.normal, material.roughness, material.metalness,
         material.ambientOcclusion, material.emission]
    }

    private static func configureSampling(_ property: SCNMaterialProperty, repeats: Float?) {
        property.mipFilter = .linear
        property.minificationFilter = .linear
        property.magnificationFilter = .linear
        property.maxAnisotropy = 8
        if let repeats {
            property.wrapS = .repeat
            property.wrapT = .repeat
            property.contentsTransform = SCNMatrix4MakeScale(repeats, repeats, 1)
        }
    }
}
