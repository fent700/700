import Foundation
import SceneKit

/// Reflective windows on the generated facades and curtain walls. Window panes
/// are the glossy texels of each facade's roughness map (0.06–0.07, walls and
/// frames are 0.4–0.85), so a surface modifier turns just those texels into a
/// near-mirror coated glass: metalness 0.88, roughness 0.05. Metal F0 is the
/// pane's albedo (a dark sky tint), and SceneKit's PBR adds the Fresnel rise at
/// grazing angles, so facades mirror the IBL sky, sunset band, neon bounce and
/// skyline, strongest down a street. Night-time lit rooms are emission and
/// unaffected. LOD mid copies keep it; far copies drop it.
enum WindowShader {
    static let surface = """
    #pragma body
    float gdaPane = 1.0 - smoothstep(0.12, 0.25, _surface.roughness);
    _surface.metalness = mix(_surface.metalness, 0.88, gdaPane);
    _surface.roughness = mix(_surface.roughness, 0.05, gdaPane);
    // Glass is flat: the wall's plaster / stone normal map made panes mirror a
    // speckled, asphalt-like mess. Panes use the face normal.
    _surface.normal = normalize(mix(_surface.normal, _surface.geometryNormal, gdaPane));
    """

    static func apply(to material: SCNMaterial) {
        var modifiers = material.shaderModifiers ?? [:]
        modifiers[.surface] = surface
        material.shaderModifiers = modifiers
    }
}
