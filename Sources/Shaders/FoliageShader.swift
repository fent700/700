import Foundation
import SceneKit
import simd
import UIKit

/// Leaves: alpha-tested cutout (no blending, so no sorting and full depth
/// writes), double-sided, and wind in the vertex stage.
///
/// Wind blows the way the clouds drift (toward the west-south-west). Each
/// plant bends from its base: nothing at the roots, the crown most, so a tall
/// palm sways ~20–35 cm and a shrub a few cm. It leans a little downwind,
/// rocks back and forth, and gusts roll across the city along the wind (the
/// phase travels with distance downwind, so neighbouring trees move in turn
/// rather than in lockstep). On top, a small fast flutter of the leaves.
///
/// Computed in world space and converted back into the node's space, so it
/// works the same on batched city chunks (world coordinates) and on scaled
/// instances (hero palms, trees). `gdaWind` is the per-material scale (1 =
/// shrubs and palms); `gdaWindNow` is the weather (`setStrength`, ~0.7 calm to
/// ~1.35 under heavy cloud), pushed to every foliage material including the
/// LOD copies. Both are uniforms: changing them never recompiles anything.
enum FoliageShader {
    static let windKey = "gdaWind"
    static let strengthKey = "gdaWindNow"
    /// Horizontal direction the wind blows toward (matches the cloud drift in `CloudField`).
    static let direction = simd_normalize(SIMD2<Float>(-1, -0.35))

    static let geometry = """
    #pragma arguments
    float gdaWind;
    float gdaWindNow;
    #pragma body
    float4 gdaWorld = scn_node.modelTransform * _geometry.position;
    float3 gdaRoot = scn_node.modelTransform[3].xyz;
    float gdaHeight = clamp(gdaWorld.y - max(gdaRoot.y, 0.0) - 0.1, 0.0, 14.0);
    float2 gdaDir = float2(-0.9435, -0.3302);
    float2 gdaSide = float2(-gdaDir.y, gdaDir.x);
    float gdaT = scn_frame.time;
    float gdaAlong = dot(gdaWorld.xz, gdaDir);
    float gdaStrength = gdaWind * max(gdaWindNow, 0.0);
    // Gusts roll downwind across the city (~0.2 … 1).
    float gdaGust = 0.6 + 0.4 * sin(gdaT * 0.27 - gdaAlong * 0.02);
    // Per-plant rocking (instances get their own phase from their position).
    float gdaWave = gdaT * 1.25 - gdaAlong * 0.09 + dot(gdaRoot.xz, float2(0.71, 0.53));
    float gdaRock = sin(gdaWave) + 0.3 * sin(gdaWave * 2.3 + 1.1);
    // Bend: grows with height, flattening toward the top of tall trees.
    float gdaBend = 0.04 * gdaHeight * (1.0 - gdaHeight / 30.0) * gdaStrength;
    float gdaPush = 0.4 * gdaGust + (0.25 + 0.35 * gdaGust) * gdaRock;
    float2 gdaSway = gdaDir * gdaPush + gdaSide * (0.22 * gdaGust * cos(gdaWave * 0.77 + 0.6));
    float3 gdaOffset = float3(gdaSway.x, 0.0, gdaSway.y) * gdaBend;
    // Bending shortens the plant a touch (keeps the crown from stretching).
    gdaOffset.y = -0.5 * dot(gdaOffset.xz, gdaOffset.xz) / max(gdaHeight, 0.5);
    // Leaf flutter: small, fast, per vertex.
    float gdaFlutterPhase = gdaT * 6.3 + dot(gdaWorld.xyz, float3(1.7, 2.3, 1.9));
    gdaOffset += float3(0.6, 1.0, 0.6) * (sin(gdaFlutterPhase) * 0.012 * min(gdaHeight, 3.0) / 3.0 * gdaGust * gdaStrength);
    _geometry.position.xyz += (scn_node.inverseModelTransform * float4(gdaOffset, 0.0)).xyz;
    """

    // MARK: Weather

    private static let lock = NSLock()
    private static let materials = NSHashTable<SCNMaterial>.weakObjects()
    private static var strength: Float = 1

    /// Tracks a foliage material (and LOD copies of one) so the weather reaches it.
    static func register(_ material: SCNMaterial) {
        lock.withLock {
            materials.add(material)
            material.setValue(NSNumber(value: strength), forKey: strengthKey)
        }
    }

    /// Copies the wind arguments onto an LOD copy of a foliage material and tracks it.
    static func copyArguments(from material: SCNMaterial, to copy: SCNMaterial) {
        guard material.shaderModifiers?[.geometry] == geometry else { return }
        copy.setValue(material.value(forKey: windKey) ?? NSNumber(value: 1), forKey: windKey)
        register(copy)
    }

    /// Current wind (weather), pushed to every foliage material when it moves.
    static func setStrength(_ value: Float) {
        lock.withLock {
            guard abs(value - strength) > 0.01 else { return }
            strength = value
            let number = NSNumber(value: value)
            for material in materials.allObjects { material.setValue(number, forKey: strengthKey) }
        }
    }

    static var currentStrength: Float { lock.withLock { strength } }

    /// Wind from cloud cover (0.15 scattered … 0.8 overcast): calm under a clear
    /// sky, gusty under a heavy one.
    static func strength(forCoverage coverage: Float) -> Float {
        0.7 + 0.65 * min(max((coverage - 0.15) / 0.65, 0), 1)
    }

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
        register(material)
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
