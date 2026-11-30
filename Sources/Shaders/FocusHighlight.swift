import Foundation
import SceneKit
import simd

/// GTA 6 Focus highlight: while Focus is on, people get a soft white rim glow
/// and police cruisers a red one, so targets pop out of the slowed, dimmed
/// world.
///
/// It's a fragment shader modifier installed once at load (before the first
/// frame, so nothing recompiles mid-game) on the shared pedestrian materials
/// and on every LOD level of the cruiser's body materials. Focus only changes
/// the `gdaFocusGlow` uniform (0 … 1, faded over a quarter second); at 0 the
/// shader skips the work.
enum FocusHighlight {
    static let amountKey = "gdaFocusGlow"
    static let tintKey = "gdaFocusTint"

    static let people = SIMD3<Float>(1.0, 0.93, 0.8)
    static let police = SIMD3<Float>(1.0, 0.16, 0.12)

    static let source = """
    #pragma arguments
    float gdaFocusGlow;
    float3 gdaFocusTint;
    #pragma body
    if (gdaFocusGlow > 0.001) {
        float gdaFacing = saturate(dot(normalize(_surface.normal), normalize(_surface.view)));
        float gdaRim = pow(1.0 - gdaFacing, 2.4);
        _output.color.rgb += gdaFocusTint * (gdaRim * 1.5 + 0.07) * gdaFocusGlow * _output.color.a;
    }
    """

    /// Adds the modifier (skipped on materials that already carry a fragment
    /// modifier, such as Fresnel car glass). Returns true if installed.
    @discardableResult
    static func install(on material: SCNMaterial, tint: SIMD3<Float>) -> Bool {
        if material.shaderModifiers?[.fragment] == source { return true }
        if material.shaderModifiers?[.fragment] != nil { return false }
        var modifiers = material.shaderModifiers ?? [:]
        modifiers[.fragment] = source
        material.shaderModifiers = modifiers
        material.setValue(NSNumber(value: 0), forKey: amountKey)
        material.setValue(NSValue(scnVector3: SCNVector3(tint.x, tint.y, tint.z)), forKey: tintKey)
        return true
    }

    /// Every material drawn for `root` at any LOD level (wheels included).
    static func materials(under roots: [SCNNode], library: LODLibrary?) -> [SCNMaterial] {
        var seen = Set<ObjectIdentifier>()
        var result: [SCNMaterial] = []
        func add(_ geometry: SCNGeometry?) {
            for material in geometry?.materials ?? [] where seen.insert(ObjectIdentifier(material)).inserted {
                result.append(material)
            }
        }
        for root in roots {
            root.enumerateHierarchy { node, _ in
                guard let geometry = node.geometry else { return }
                add(geometry)
                if let set = library?.set(for: geometry) {
                    add(set.high)
                    add(set.mid)
                    add(set.far)
                }
            }
        }
        return result
    }

    static func set(_ amount: Float, on materials: [SCNMaterial]) {
        let value = NSNumber(value: amount)
        for material in materials { material.setValue(value, forKey: amountKey) }
    }
}
