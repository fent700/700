import Foundation
import SceneKit
import UIKit
import simd

/// Calibrates imported car materials for physically based rendering.
///
/// Downloaded car models arrive with whatever their exporter produced
/// (often one flat colour per part). Each material is classified, from its
/// name, the names of the meshes that use it, emission, colour and how much
/// of the body it covers, into a role, and replaced by a tuned copy:
///
/// | role   | base                                         | extra                                      |
/// |--------|----------------------------------------------|--------------------------------------------|
/// | paint  | metalness 0.7 (0.6 textured / dark), rough 0.16 (0.2 textured) | clear coat 1.0 @ 0.05: the sharp second lobe that carries sky, sunset and neon reflections |
/// | glass  | dark tint, rough 0.03                        | `VehicleShaders.glass` Fresnel transparency |
/// | chrome | metalness 1, rough 0.1                       |                                            |
/// | rubber | albedo 0.035, rough 0.88                     |                                            |
/// | trim   | rough 0.6, dielectric                        |                                            |
/// | lamp   | rough 0.08, lens clear coat                  | emission brightens at night (`NightLights`) |
///
/// **Only glass is ever transparent.** A material is glass only when its own
/// name, or every mesh that uses it, says glass / window / windshield /
/// windscreen, and it covers less than a quarter of the body. Everything else
/// is forced fully opaque (`.replace` blending, depth writes, alpha ignored).
/// The importer often fills a material's `transparent` slot (an opacity colour
/// or the base-colour alpha) even on solid parts; treating that as glass was
/// what turned whole cars into dark see-through ghosts.
///
/// Reflections come from the scene's image-based lighting (sky, sun glow, neon
/// bounce and a city skyline band, see `ProceduralTextures.environmentSky`).
/// LOD copies drop the clear coat beyond 55 m and the normal map / glass shader
/// beyond 130 m; the opaque settings carry over to every copy.
enum VehicleMaterials {
    enum Role: String {
        case paint, glass, chrome, rubber, trim, lamp
    }

    static let glassWords = ["glass", "window", "windshield", "windscreen"]

    /// Tuned copies for `materials`, keyed by the original's identifier.
    /// - Parameters:
    ///   - areas: surface area (m²) each material covers on this part, same order
    ///   - sourceNames: names of the nodes / geometries using each material, same order
    ///   - wheel: true for wheel meshes (tyre / rim split instead of paint)
    ///   - label: for the classification log (Debug builds and the screenshot tour)
    static func tune(_ materials: [SCNMaterial], areas: [Float], sourceNames: [[String]] = [], wheel: Bool,
                     label: String = "") -> [ObjectIdentifier: SCNMaterial] {
        let total = max(areas.reduce(0, +), 0.0001)
        var roles = materials.indices.map { index in
            classify(materials[index], meshNames: sourceNames.indices.contains(index) ? sourceNames[index] : [],
                     share: (areas.indices.contains(index) ? areas[index] : 0) / total, wheel: wheel)
        }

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
            if role != .glass { makeOpaque(copy) }
            result[ObjectIdentifier(material)] = copy
            if logClassification {
                let share = (areas.indices.contains(index) ? areas[index] : 0) / total
                let meshes = sourceNames.indices.contains(index) ? sourceNames[index].prefix(3).joined(separator: ",") : ""
                print(String(format: "VehicleMaterials %@ '%@' [%@] %.0f%% -> %@", label, material.name ?? "",
                             meshes, share * 100, role.rawValue))
            }
        }
        return result
    }

    /// Debug builds, or the CI screenshot tour, print every classification.
    static var logClassification: Bool = {
        #if DEBUG
        return true
        #else
        return ProcessInfo.processInfo.arguments.contains("-GDATour")
        #endif
    }()

    /// Strictly opaque: full alpha, no blending, depth read and write. Any alpha
    /// in the base-colour texture or `transparent` slot is ignored.
    static func makeOpaque(_ material: SCNMaterial) {
        material.transparent.contents = nil
        material.transparency = 1
        material.transparencyMode = .aOne
        material.blendMode = .replace
        material.writesToDepthBuffer = true
        material.readsFromDepthBuffer = true
        if material.shaderModifiers?[.fragment] == VehicleShaders.glass {
            material.shaderModifiers = nil
        }
    }

    // MARK: - Classification

    private static func classify(_ material: SCNMaterial, meshNames: [String], share: Float, wheel: Bool) -> Role? {
        let name = (material.name ?? "").lowercased()
        func has(_ words: [String]) -> Bool { words.contains { name.contains($0) } }
        let lowerMeshes = meshNames.map { $0.lowercased() }
        func meshesAll(_ words: [String]) -> Bool {
            !lowerMeshes.isEmpty && lowerMeshes.allSatisfy { mesh in words.contains { mesh.contains($0) } }
        }

        // Glass by name only, and never a big share of the body (a shared atlas
        // material named "Glass_1" must not turn the whole car see-through).
        if !wheel, share < 0.25, has(glassWords) || meshesAll(glassWords) { return .glass }
        // Lamps by name, or by emission on a small part. Importers often copy the base
        // colour into emission on whole atlases (wheels, body panels): those would glow at night.
        if !wheel, has(["light", "lamp", "led", "emiss", "indicator", "signal", "reflector", "lens"]), share < 0.25 {
            return .lamp
        }
        if !wheel, isEmissive(material), share < 0.06 { return .lamp }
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

    /// Paint colours: more saturation, and never so dark the clear coat has nothing to sit on.
    private static func vividPaint(_ color: UIColor) -> UIColor {
        var h: CGFloat = 0, sat: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard color.getHue(&h, saturation: &sat, brightness: &b, alpha: &a) else { return color }
        guard sat > 0.12 else { return UIColor(hue: h, saturation: sat, brightness: b, alpha: 1) }   // white / grey / black stay neutral
        return UIColor(hue: h, saturation: min(sat * 1.25, 1), brightness: max(b, 0.35), alpha: 1)
    }

    // MARK: - Calibration

    private static func apply(_ role: Role, to material: SCNMaterial) {
        material.lightingModel = .physicallyBased
        switch role {
        case .paint:
            let textured = PBRMaterialFactory.hasTexture(material.diffuse)
            let flat = material.diffuse.contents as? UIColor
            let dark = flat.map { luminance($0) < 0.12 } ?? false
            if let flat { material.diffuse.contents = vividPaint(flat) }
            if !PBRMaterialFactory.hasTexture(material.metalness) {
                material.metalness.contents = NSNumber(value: textured || dark ? 0.6 : 0.7)
            }
            if !PBRMaterialFactory.hasTexture(material.roughness) {
                material.roughness.contents = NSNumber(value: textured ? 0.2 : 0.16)
            }
            material.clearCoat.contents = NSNumber(value: 1.0)
            material.clearCoatRoughness.contents = NSNumber(value: 0.05)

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
            material.roughness.contents = NSNumber(value: 0.1)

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
