import Foundation
import SceneKit
import UIKit
import simd

/// Calibrates imported car materials for physically based rendering.
///
/// Downloaded car models arrive with whatever their exporter produced
/// (often one flat colour per part). Each material is classified, from its
/// name, transparency, emission, colour and how much of the body it covers,
/// into a role, and replaced by a tuned copy:
///
/// | role   | base                                   | extra                                      |
/// |--------|----------------------------------------|--------------------------------------------|
/// | paint  | metalness 0.45 (0.25 dark), rough 0.38 | clear coat 1.0 @ 0.04: the sharp second lobe that carries sky and sunset reflections |
/// | glass  | dark tint, rough 0.03                  | `VehicleShaders.glass` Fresnel transparency |
/// | chrome | metalness 1, rough 0.12                |                                            |
/// | rubber | albedo 0.035, rough 0.88               |                                            |
/// | trim   | rough 0.6, dielectric                  |                                            |
/// | lamp   | rough 0.08, lens clear coat            | emission brightens at night (`NightLights`) |
///
/// Reflections come from the scene's image-based lighting (sky, sun glow and
/// a city skyline band, see `ProceduralTextures.environmentSky`). LOD copies
/// drop the clear coat beyond 55 m and the normal map / glass shader beyond 130 m.
enum VehicleMaterials {
    enum Role: String {
        case paint, glass, chrome, rubber, trim, lamp
    }

    /// Tuned copies for `materials`, keyed by the original's identifier.
    /// - Parameters:
    ///   - areas: surface area (m²) each material covers on this part, same order
    ///   - wheel: true for wheel meshes (tyre / rim split instead of paint)
    static func tune(_ materials: [SCNMaterial], areas: [Float], wheel: Bool) -> [ObjectIdentifier: SCNMaterial] {
        var roles = materials.map { classify($0, wheel: wheel) }

        // Paint: the largest unclassified surface, plus any other big panels.
        if !wheel {
            let candidates = roles.indices.filter { roles[$0] == nil }
            let largest = candidates.map { areas.indices.contains($0) ? areas[$0] : 0 }.max() ?? 0
            for index in candidates {
                let area = areas.indices.contains(index) ? areas[index] : 0
                roles[index] = area >= largest * 0.12 && largest > 0 ? .paint : .trim
            }
        }

        var result: [ObjectIdentifier: SCNMaterial] = [:]
        for (index, material) in materials.enumerated() {
            let role = roles[index] ?? (wheel ? wheelRole(material) : .trim)
            guard let copy = material.copy() as? SCNMaterial else { continue }
            copy.name = (material.name ?? "material") + ".\(role.rawValue)"
            apply(role, to: copy)
            result[ObjectIdentifier(material)] = copy
        }
        return result
    }

    // MARK: - Classification

    private static func classify(_ material: SCNMaterial, wheel: Bool) -> Role? {
        let name = (material.name ?? "").lowercased()
        func has(_ words: [String]) -> Bool { words.contains { name.contains($0) } }

        if has(["glass", "window", "windshield", "windscreen", "visor"]) || isTransparent(material) { return .glass }
        if has(["light", "lamp", "led", "emiss", "indicator", "signal", "reflector", "lens"]) || isEmissive(material) {
            return .lamp
        }
        if has(["tire", "tyre", "rubber"]) { return .rubber }
        if has(["chrome", "rim", "alloy", "exhaust", "steel", "silver", "mirror", "metal_", "badge", "logo"]) {
            return .chrome
        }
        if has(["interior", "seat", "dash", "underbody", "under", "plastic", "trim", "carpet", "floor", "engine",
                "grill", "grille", "wheelba", "arch", "black", "matte", "shadow", "inner"]) {
            return .trim
        }
        if wheel { return wheelRole(material) }
        // Near-black flat colours are plastics, not paint.
        if let color = material.diffuse.contents as? UIColor, luminance(color) < 0.05 { return .trim }
        if has(["body", "paint", "carpaint", "car_paint", "exterior", "shell"]) { return .paint }
        return nil
    }

    private static func wheelRole(_ material: SCNMaterial) -> Role {
        if let color = material.diffuse.contents as? UIColor {
            return luminance(color) < 0.12 ? .rubber : .chrome
        }
        return .rubber
    }

    private static func isTransparent(_ material: SCNMaterial) -> Bool {
        if material.transparency < 0.98 { return true }
        if let color = material.diffuse.contents as? UIColor {
            var alpha: CGFloat = 1
            color.getRed(nil, green: nil, blue: nil, alpha: &alpha)
            if alpha < 0.98 { return true }
        }
        return material.transparent.contents != nil && !(material.transparent.contents is NSNumber)
    }

    private static func isEmissive(_ material: SCNMaterial) -> Bool {
        if let color = material.emission.contents as? UIColor { return luminance(color) > 0.08 }
        return PBRMaterialFactory.hasTexture(material.emission)
    }

    private static func luminance(_ color: UIColor) -> Float {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        if !color.getRed(&r, green: &g, blue: &b, alpha: &a) {
            var white: CGFloat = 0
            color.getWhite(&white, alpha: &a)
            return Float(white)
        }
        return Float(0.2126 * r + 0.7152 * g + 0.0722 * b)
    }

    // MARK: - Calibration

    private static func apply(_ role: Role, to material: SCNMaterial) {
        material.lightingModel = .physicallyBased
        switch role {
        case .paint:
            let textured = PBRMaterialFactory.hasTexture(material.diffuse)
            let dark = (material.diffuse.contents as? UIColor).map { luminance($0) < 0.12 } ?? false
            if !PBRMaterialFactory.hasTexture(material.metalness) {
                material.metalness.contents = NSNumber(value: dark ? 0.25 : (textured ? 0.3 : 0.45))
            }
            if !PBRMaterialFactory.hasTexture(material.roughness) {
                material.roughness.contents = NSNumber(value: 0.38)
            }
            material.clearCoat.contents = NSNumber(value: 1.0)
            material.clearCoatRoughness.contents = NSNumber(value: 0.04)

        case .glass:
            material.diffuse.contents = UIColor(red: 0.05, green: 0.065, blue: 0.075, alpha: 1)
            material.metalness.contents = NSNumber(value: 0.0)
            material.roughness.contents = NSNumber(value: 0.03)
            material.transparent.contents = nil
            material.transparency = 1
            material.normal.contents = nil
            VehicleShaders.makeGlass(material, opacity: 0.42)

        case .chrome:
            if !PBRMaterialFactory.hasTexture(material.diffuse) {
                material.diffuse.contents = UIColor(white: 0.86, alpha: 1)
            }
            material.metalness.contents = NSNumber(value: 1.0)
            material.roughness.contents = NSNumber(value: 0.12)

        case .rubber:
            if !PBRMaterialFactory.hasTexture(material.diffuse) {
                material.diffuse.contents = UIColor(white: 0.035, alpha: 1)
            }
            material.metalness.contents = NSNumber(value: 0.0)
            material.roughness.contents = NSNumber(value: 0.88)

        case .trim:
            material.metalness.contents = NSNumber(value: 0.0)
            if !PBRMaterialFactory.hasTexture(material.roughness) {
                material.roughness.contents = NSNumber(value: 0.6)
            }

        case .lamp:
            material.metalness.contents = NSNumber(value: 0.0)
            material.roughness.contents = NSNumber(value: 0.08)
            material.clearCoat.contents = NSNumber(value: 0.6)
            material.clearCoatRoughness.contents = NSNumber(value: 0.05)
            if material.emission.contents == nil {
                material.emission.contents = material.diffuse.contents
            }
            NightLights.shared.register(material, day: 0.5, night: 1.6)
        }
    }
}
