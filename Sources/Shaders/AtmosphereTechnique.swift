import SceneKit
import simd

/// Post effects that need the depth buffer, as one `SCNTechnique` on the scene
/// renderer (shaders: AtmosphereTechnique.metal):
/// - screen-space reflections on the wet roads (characters, cars, kerbs and lamp
///   posts mirrored in puddles; misses keep the asphalt shader's analytic sky);
/// - aerial haze: height-dependent extinction along each view ray, sky-coloured
///   in-scattering and a forward-scattering glow around the sun.
///
/// SceneKit leaves `scn_frame` empty in DRAW_QUAD passes, so the camera and the
/// lighting are technique symbols, refreshed every frame by `update`. In Metal
/// they arrive packed by field name into one struct (`GdaFrame`, buffer 0).
enum AtmosphereTechnique {
    /// Per-frame lighting inputs (from `EnvironmentController`).
    struct Lighting {
        var toSun = SIMD3<Float>(0, 1, 0)
        var sunVisibility: Float = 1
        /// Linear RGB.
        var sunColor = SIMD3<Float>(1, 0.85, 0.7)
        var sunGlow: Float = 0.6
        /// Linear RGB in-scattered by the haze.
        var hazeColor = SIMD3<Float>(0.6, 0.62, 0.66)
        /// Extinction per metre at ground level.
        var hazeDensity: Float = 0.0022
        /// 1 / scale height of the haze layer (m⁻¹).
        var hazeFalloff: Float = 1.0 / 45
        var reflections = true
        var haze = true
    }

    /// Player-vision effects, applied in the composite pass (so they show on
    /// every render path, simulator included).
    struct Vision {
        /// Darkening along the bottom edge, 0 … ~0.3.
        var bottomShade: Float = 0.12
        /// Edge softness, 0 … 1 (a slight amount always; more when hurt).
        var edgeBlur: Float = 0.2
        /// Colour drained, 0 … 1.
        var desaturate: Float = 0
        /// Dark-red edges, 0 … 1.
        var red: Float = 0
        /// Heartbeat squeeze, 0 … 1 (edges close in and darken on each beat).
        var pulse: Float = 0
        /// Hit flash, 0 … 1.
        var flash: Float = 0
        /// Fade to black, 0 … 1 (WASTED → waking up).
        var fade: Float = 0
        /// Whole-frame blur, 0 … 1 (weapon wheel open).
        var fullBlur: Float = 0
        /// Focus: world greyed out, 0 … 1.
        var focusGrey: Float = 0
    }

    /// Symbol name for each `GdaFrame` field, with its GLSL-style type.
    private static let symbols: [(field: String, type: String)] = [
        ("gdaView", "mat4"), ("gdaInverseView", "mat4"), ("gdaLens", "vec4"), ("gdaSun", "vec4"),
        ("gdaSunColor", "vec4"), ("gdaHaze", "vec4"), ("gdaParams", "vec4"),
        ("gdaVision", "vec4"), ("gdaVision2", "vec4"), ("gdaVision3", "vec4"),
    ]
    private static func symbolName(_ field: String) -> String { field + "Symbol" }

    /// Functions come from the default library (the app's default.metallib).
    /// `debug`: the first pass writes diagnostic colours and the second shows
    /// them unblended (shader smoke tool only).
    static func makeTechnique(debug: Bool = false) -> SCNTechnique? {
        let quad = "gda_ssr_vertex"
        var values: [String: Any] = [:]
        var declarations: [String: Any] = [:]
        for symbol in symbols {
            values[symbol.field] = symbolName(symbol.field)
            declarations[symbolName(symbol.field)] = ["type": symbol.type]
        }
        var traceInputs = values
        traceInputs["colorSampler"] = "COLOR"
        traceInputs["depthSampler"] = "DEPTH"
        var compositeInputs = values
        compositeInputs["colorSampler"] = "COLOR"
        compositeInputs["depthSampler"] = "DEPTH"
        compositeInputs["reflectSampler"] = "gdaReflect"
        let definition: [String: Any] = [
            "sequence": ["gda_ssr_trace", "gda_ssr_composite"],
            "symbols": declarations,
            "targets": [
                "gdaReflect": ["type": "color", "format": "rgba16f", "scaleFactor": 0.5] as [String: Any],
            ],
            "passes": [
                "gda_ssr_trace": [
                    "draw": "DRAW_QUAD",
                    "metalVertexShader": quad,
                    "metalFragmentShader": debug ? "gda_ssr_debug" : "gda_ssr_trace",
                    "inputs": traceInputs,
                    "outputs": ["color": "gdaReflect"],
                    "colorStates": ["clear": true, "clearColor": "0 0 0 0"],
                ] as [String: Any],
                "gda_ssr_composite": [
                    "draw": "DRAW_QUAD",
                    "metalVertexShader": quad,
                    "metalFragmentShader": debug ? "gda_ssr_show" : "gda_ssr_composite",
                    // The final COLOR target is not the scene texture: read the scene
                    // and write every pixel (no blending onto undefined contents).
                    "inputs": compositeInputs,
                    "outputs": ["color": "COLOR"],
                ] as [String: Any],
            ],
        ]
        return SCNTechnique(dictionary: definition)
    }

    /// Shared instance for the game (default library).
    @MainActor static let shared: SCNTechnique? = makeTechnique()

    /// Hands this frame's camera and lighting to the technique (render thread,
    /// before drawing).
    static func update(_ technique: SCNTechnique, camera: SCNNode, viewport: CGSize, lighting: Lighting,
                       vision: Vision = Vision()) {
        guard let lens = camera.camera, viewport.width > 1, viewport.height > 1 else { return }
        let projection = simd_float4x4(lens.projectionTransform(withViewportSize: viewport))
        let inverseView = camera.presentation.simdWorldTransform
        let view = simd_inverse(inverseView)
        func set(_ field: String, _ value: NSValue) { technique.setValue(value, forKey: symbolName(field)) }
        func vector(_ v: SIMD4<Float>) -> NSValue { NSValue(scnVector4: SCNVector4(v)) }
        set("gdaView", NSValue(scnMatrix4: SCNMatrix4(view)))
        set("gdaInverseView", NSValue(scnMatrix4: SCNMatrix4(inverseView)))
        set("gdaLens", vector(SIMD4<Float>(projection.columns.0.x, projection.columns.1.y,
                                           Float(lens.zNear), Float(lens.zFar))))
        set("gdaSun", vector(SIMD4<Float>(simd_normalize(lighting.toSun), lighting.sunVisibility)))
        set("gdaSunColor", vector(SIMD4<Float>(lighting.sunColor, lighting.sunGlow)))
        set("gdaHaze", vector(SIMD4<Float>(lighting.hazeColor, lighting.hazeDensity)))
        set("gdaParams", vector(SIMD4<Float>(lighting.reflections ? 1 : 0, lighting.hazeFalloff,
                                             lighting.haze ? 1 : 0, vision.fade)))
        set("gdaVision", vector(SIMD4<Float>(vision.bottomShade, vision.edgeBlur, vision.desaturate, vision.red)))
        set("gdaVision2", vector(SIMD4<Float>(vision.pulse, Float(viewport.width / viewport.height), vision.flash,
                                              vision.fullBlur)))
        set("gdaVision3", vector(SIMD4<Float>(vision.focusGrey, 0, 0, 0)))
    }
}
