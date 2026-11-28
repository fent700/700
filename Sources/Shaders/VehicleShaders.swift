import Foundation
import SceneKit

/// Shader modifiers for vehicle materials (Foundation + SceneKit only, so the
/// CI smoke render can compile them on macOS).
enum VehicleShaders {
    static let glassOpacityKey = "gdaGlassOpacity"

    /// Tinted car glass with a grazing-angle Fresnel: looking straight through,
    /// you see the dark cabin behind a light tint; toward the edges of the
    /// windscreen and the side windows the glass turns into a mirror of the sky
    /// and the city (the IBL reflection is kept and transmission drops), the way
    /// real glass goes from ~4 % to ~100 % reflective.
    static let glass = """
    #pragma transparent
    #pragma arguments
    float gdaGlassOpacity;

    #pragma body
    float gdaGlassNdotV = saturate(abs(dot(normalize(_surface.normal), normalize(_surface.view))));
    float gdaGlassFresnel = pow(1.0 - gdaGlassNdotV, 5.0);
    _output.color.a = mix(gdaGlassOpacity, 0.96, gdaGlassFresnel);
    """

    /// Turns `material` into tinted glass. `opacity` is how much of the scene
    /// behind is blocked when looking straight through (0.3 ≈ light tint).
    static func makeGlass(_ material: SCNMaterial, opacity: Float) {
        var modifiers = material.shaderModifiers ?? [:]
        modifiers[.fragment] = glass
        material.shaderModifiers = modifiers
        material.setValue(NSNumber(value: opacity), forKey: glassOpacityKey)
        material.blendMode = .alpha
        material.transparencyMode = .singleLayer
        material.writesToDepthBuffer = false
        material.isDoubleSided = false
    }
}
