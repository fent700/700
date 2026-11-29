import Foundation
import SceneKit
import UIKit

/// Leaves: alpha-tested cutout (no blending, so no sorting and full depth
/// writes), double-sided, and a gentle wind sway in the vertex stage.
///
/// Sway is computed in world space (height above the street, a travelling
/// phase across the city, two incommensurate frequencies) and converted back
/// into the node's space, so it works the same on batched city chunks (world
/// coordinates) and on scaled instances (hero palms, trees). Trunks barely
/// move; crowns 3–8 cm.
enum FoliageShader {
    static let windKey = "gdaWind"

    static let geometry = """
    #pragma arguments
    float gdaWind;
    #pragma body
    float4 gdaWorld = scn_node.modelTransform * _geometry.position;
    float gdaHeight = clamp(gdaWorld.y - 0.15, 0.0, 9.0);
    float gdaPhase = dot(gdaWorld.xz, float2(0.37, 0.29)) + scn_frame.time * 1.55;
    float gdaGust = 0.65 + 0.35 * sin(scn_frame.time * 0.31 + gdaWorld.x * 0.02);
    float3 gdaOffset = float3(sin(gdaPhase) + 0.35 * sin(gdaPhase * 2.7),
                              0.0,
                              cos(gdaPhase * 0.83)) * (gdaWind * gdaGust * 0.022 * pow(gdaHeight, 0.75));
    _geometry.position.xyz += (scn_node.inverseModelTransform * float4(gdaOffset, 0.0)).xyz;
    """

    static let cutout = """
    #pragma body
    if (_surface.diffuse.a < 0.42) {
        discard_fragment();
    }
    """

    /// - Parameters:
    ///   - cutout: alpha-test the base colour (leaf cards); false for solid leaf meshes.
    ///   - wind: sway strength (1 = shrubs and palms).
    static func apply(to material: SCNMaterial, cutout: Bool, wind: Float = 1) {
        var modifiers = material.shaderModifiers ?? [:]
        modifiers[.geometry] = geometry
        if cutout { modifiers[.surface] = FoliageShader.cutout }
        material.shaderModifiers = modifiers
        material.setValue(NSNumber(value: wind), forKey: windKey)
        material.isDoubleSided = true
        material.transparent.contents = nil
        material.transparency = 1
        material.blendMode = .replace
        material.writesToDepthBuffer = true
        material.readsFromDepthBuffer = true
        material.lightingModel = .physicallyBased
        if !PBRMaterialFactory.hasTexture(material.roughness) {
            material.roughness.contents = NSNumber(value: 0.72)
        }
        material.metalness.contents = NSNumber(value: 0)
    }

    /// Applies to every material under `root`; cutout where the base colour is a PNG (has alpha).
    static func applyAll(in root: SCNNode, wind: Float = 1) {
        var done = Set<ObjectIdentifier>()
        root.enumerateHierarchy { node, _ in
            for material in node.geometry?.materials ?? [] where done.insert(ObjectIdentifier(material)).inserted {
                apply(to: material, cutout: hasAlpha(material), wind: wind)
            }
        }
    }

    static func hasAlpha(_ material: SCNMaterial) -> Bool {
        switch material.diffuse.contents {
        case let url as URL: return url.pathExtension.lowercased() == "png"
        case let path as String: return path.lowercased().hasSuffix(".png")
        case let image as UIImage:
            guard let alpha = image.cgImage?.alphaInfo else { return false }
            return alpha != .none && alpha != .noneSkipLast && alpha != .noneSkipFirst
        default:
            return material.transparent.contents != nil
        }
    }
}
