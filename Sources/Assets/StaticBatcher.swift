import Foundation
import SceneKit

/// Merges static geometry into one `SCNGeometry` with one element per material.
///
/// SceneKit has no public GPU-instancing API, so for a city made of many copies
/// of a few models the effective way to keep draw calls down is static
/// batching: every building, palm and road marking in a chunk becomes a single
/// node, drawn with one draw call per distinct material.
///
/// Geometry that can't be merged (skinned/morphed meshes, lines, packed vertex
/// formats) is kept as plain child nodes.
enum StaticBatcher {

    struct Result {
        let node: SCNNode
        let drawCalls: Int
        let triangles: Int
        /// The merged-geometry child (nil if nothing could be merged); LODSystem swaps its geometry.
        let geometryNode: SCNNode?
        /// The gathered triangles, kept so LOD meshes can be simplified from them.
        let soup: TriangleSoup
    }

    static func batch(_ root: SCNNode, name: String) -> Result {
        let soup = TriangleSoup()
        soup.collect(root, in: root)

        let result = SCNNode()
        result.name = name
        var drawCalls = 0
        var geometryNode: SCNNode?

        if let geometry = soup.makeGeometry() {
            let batched = SCNNode(geometry: geometry)
            batched.name = "\(name).batched"
            batched.castsShadow = true
            result.addChildNode(batched)
            drawCalls += geometry.elements.count
            geometryNode = batched
        }
        for leftover in soup.leftovers {
            result.addChildNode(leftover)
            drawCalls += max(leftover.geometry?.elements.count ?? 1, 1)
        }
        return Result(node: result, drawCalls: drawCalls, triangles: soup.triangleCount,
                      geometryNode: geometryNode, soup: soup)
    }
}
