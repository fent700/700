import Foundation
import Metal
import SceneKit
import UIKit

/// Bridges SceneKit materials to the Metal functions compiled from
/// Sources/Shaders/*.metal into the app's default.metallib.
enum MetalShaders {

    enum Function {
        static let testBlockVertex = "gda_testBlockVertex"
        static let testBlockFragment = "gda_testBlockFragment"
        static let skyVertex = "gda_skyVertex"
        static let skyFragment = "gda_skyFragment"
    }

    /// True when every named function was compiled into default.metallib.
    static func hasFunctions(_ names: [String]) -> Bool {
        names.allSatisfy { availableFunctions.contains($0) }
    }

    /// Function names present in the default Metal library, looked up once.
    private static let availableFunctions: Set<String> = {
        guard let device = MTLCreateSystemDefaultDevice(),
              let library = device.makeDefaultLibrary() else {
            return []
        }
        return Set(library.functionNames)
    }()

    /// Material for the test block. Uses the custom SCNProgram when the shader
    /// functions are present, otherwise a plain PBR material so the scene still
    /// renders.
    static func makeTestBlockMaterial() -> SCNMaterial {
        let material = SCNMaterial()
        let required = [Function.testBlockVertex, Function.testBlockFragment]

        if required.allSatisfy({ availableFunctions.contains($0) }) {
            let program = SCNProgram()
            program.vertexFunctionName = Function.testBlockVertex
            program.fragmentFunctionName = Function.testBlockFragment
            material.program = program
        } else {
            #if DEBUG
            print("[MetalShaders] Test block shaders missing from default.metallib; using fallback material.")
            #endif
            material.lightingModel = .physicallyBased
            material.diffuse.contents = UIColor.systemOrange
            material.roughness.contents = NSNumber(value: 0.6)
        }
        return material
    }
}
