import SceneKit

/// Screen-space reflections on the wet roads (characters, cars, kerbs and lamp
/// posts mirrored in puddles) as an `SCNTechnique` on the scene renderer.
/// Shaders: WetReflections.metal. Misses fall back to the asphalt shader's
/// analytic sky reflection, so the effect only ever adds detail.
enum WetReflections {
    /// The technique; nil if SceneKit rejected the definition.
    /// Functions come from the default library (the app's default.metallib).
    /// `debug`: the trace pass writes depth / height / ground-mask colours and the
    /// composite shows them unblended (shader smoke tool only).
    static func makeTechnique(debug: Bool = false) -> SCNTechnique? {
        let quad = "gda_ssr_vertex"
        let definition: [String: Any] = [
            "passes": [
                "gda_ssr_trace": [
                    "draw": "DRAW_QUAD",
                    "metalVertexShader": quad,
                    "metalFragmentShader": debug ? "gda_ssr_debug" : "gda_ssr_trace",
                    "inputs": ["colorSampler": "COLOR", "depthSampler": "DEPTH"],
                    "outputs": ["color": "gdaReflect"],
                    "colorStates": ["clear": true, "clearColor": "0 0 0 0"],
                ] as [String: Any],
                "gda_ssr_composite": [
                    "draw": "DRAW_QUAD",
                    "metalVertexShader": quad,
                    "metalFragmentShader": debug ? "gda_ssr_show" : "gda_ssr_composite",
                    // The final COLOR target is not the scene texture: read the scene
                    // and write every pixel (no blending onto undefined contents).
                    "inputs": ["colorSampler": "COLOR", "reflectSampler": "gdaReflect"],
                    "outputs": ["color": "COLOR"],
                ] as [String: Any],
            ],
            "sequence": ["gda_ssr_trace", "gda_ssr_composite"],
            "targets": [
                "gdaReflect": ["type": "color", "format": "rgba16f", "scaleFactor": 0.5] as [String: Any],
            ],
        ]
        return SCNTechnique(dictionary: definition)
    }

    /// Shared instance for the game (default library).
    @MainActor static let shared: SCNTechnique? = makeTechnique()
}
