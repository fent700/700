import SceneKit
import simd

/// Screen-space reflections on the wet roads (characters, cars, kerbs and lamp
/// posts mirrored in puddles) as an `SCNTechnique` on the scene renderer.
/// Shaders: WetReflections.metal. Misses fall back to the asphalt shader's
/// analytic sky reflection, so the effect only ever adds detail.
///
/// SceneKit leaves `scn_frame` empty in DRAW_QUAD passes, so the camera is
/// handed over every frame (`update`) as three technique values.
enum WetReflections {
    /// How the camera values reach the Metal arguments of the same name.
    enum Binding: String, CaseIterable {
        /// Declared technique symbols (mat4 / vec4), set as NSValues.
        case symbols
        /// Declared symbols, values as raw bytes (Metal buffer contents).
        case symbolsData
        /// Declared symbols, raw bytes set through key-value coding.
        case kvc
        /// Undeclared; raw bytes set under the argument names.
        case raw
    }

    /// The binding the game uses (verified by tools/shader-smoke).
    static let binding: Binding = .symbols

    /// Functions come from the default library (the app's default.metallib).
    /// `debug`: the trace pass writes diagnostic colours and the composite shows
    /// them unblended (shader smoke tool only).
    static func makeTechnique(debug: Bool = false, binding: Binding = WetReflections.binding) -> SCNTechnique? {
        let quad = "gda_ssr_vertex"
        var traceInputs: [String: Any] = ["colorSampler": "COLOR", "depthSampler": "DEPTH"]
        var definition: [String: Any] = [
            "sequence": ["gda_ssr_trace", "gda_ssr_composite"],
            "targets": [
                "gdaReflect": ["type": "color", "format": "rgba16f", "scaleFactor": 0.5] as [String: Any],
            ],
        ]
        if binding != .raw {
            for name in ["gdaView", "gdaInverseView", "gdaLens"] { traceInputs[name] = name }
            definition["symbols"] = [
                "gdaView": ["type": "mat4"],
                "gdaInverseView": ["type": "mat4"],
                "gdaLens": ["type": "vec4"],
            ]
        }
        definition["passes"] = [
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
                "inputs": ["colorSampler": "COLOR", "reflectSampler": "gdaReflect"],
                "outputs": ["color": "COLOR"],
            ] as [String: Any],
        ]
        return SCNTechnique(dictionary: definition)
    }

    /// Shared instance for the game (default library).
    @MainActor static let shared: SCNTechnique? = makeTechnique()

    /// Hands this frame's camera to the technique (render thread, before drawing).
    static func update(_ technique: SCNTechnique, camera: SCNNode, viewport: CGSize,
                       binding: Binding = WetReflections.binding) {
        guard let lens = camera.camera, viewport.width > 1, viewport.height > 1 else { return }
        let projection = simd_float4x4(lens.projectionTransform(withViewportSize: viewport))
        let inverseView = camera.presentation.simdWorldTransform
        let view = simd_inverse(inverseView)
        let lensValues = SIMD4<Float>(projection.columns.0.x, projection.columns.1.y,
                                      Float(lens.zNear), Float(lens.zFar))
        switch binding {
        case .symbols:
            technique.setObject(NSValue(scnMatrix4: SCNMatrix4(view)), forKeyedSubscript: "gdaView" as NSString)
            technique.setObject(NSValue(scnMatrix4: SCNMatrix4(inverseView)), forKeyedSubscript: "gdaInverseView" as NSString)
            technique.setObject(NSValue(scnVector4: SCNVector4(lensValues)), forKeyedSubscript: "gdaLens" as NSString)
        case .raw, .symbolsData:
            technique.setObject(bytes(view), forKeyedSubscript: "gdaView" as NSString)
            technique.setObject(bytes(inverseView), forKeyedSubscript: "gdaInverseView" as NSString)
            technique.setObject(bytes(lensValues), forKeyedSubscript: "gdaLens" as NSString)
        case .kvc:
            technique.setValue(bytes(view), forKey: "gdaView")
            technique.setValue(bytes(inverseView), forKey: "gdaInverseView")
            technique.setValue(bytes(lensValues), forKey: "gdaLens")
        }
    }

    private static func bytes<T>(_ value: T) -> NSData {
        var copy = value
        return NSData(bytes: &copy, length: MemoryLayout<T>.size)
    }
}
