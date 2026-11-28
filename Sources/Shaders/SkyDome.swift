import Foundation
import SceneKit
import UIKit

/// Camera-centred sky sphere drawn with the procedural Metal program in
/// SkyDome.metal. Drawn first, without depth, so everything else covers it.
/// If the shader functions are missing from default.metallib the dome is not
/// created and the scene keeps its equirect background instead.
final class SkyDome {
    let node: SCNNode
    private let radius: Float

    init?(timeOfDay: TimeOfDay, radius: Float = 800) {
        guard MetalShaders.hasFunctions([MetalShaders.Function.skyVertex, MetalShaders.Function.skyFragment]) else {
            #if DEBUG
            print("[SkyDome] Sky shaders missing from default.metallib; keeping the image background.")
            #endif
            return nil
        }
        self.radius = radius

        let program = SCNProgram()
        program.vertexFunctionName = MetalShaders.Function.skyVertex
        program.fragmentFunctionName = MetalShaders.Function.skyFragment
        program.handleBinding(ofBufferNamed: "sky", frequency: .perFrame) { stream, _, _, _ in
            var uniforms = timeOfDay.skyUniforms()
            stream.writeBytes(&uniforms, count: MemoryLayout<SkyUniforms>.stride)
        }

        let material = SCNMaterial()
        material.program = program
        material.cullMode = .front            // we're inside the sphere
        material.writesToDepthBuffer = false
        material.readsFromDepthBuffer = false
        material.isDoubleSided = false

        let sphere = SCNSphere(radius: 1)
        sphere.segmentCount = 48
        sphere.firstMaterial = material

        node = SCNNode(geometry: sphere)
        node.name = "SkyDome"
        node.renderingOrder = -1000
        node.castsShadow = false
        node.simdScale = SIMD3<Float>(repeating: radius)
    }

    /// Keep the dome centred on the camera so it never parallaxes or clips.
    func follow(_ cameraPosition: SIMD3<Float>) {
        node.simdPosition = cameraPosition
    }
}
