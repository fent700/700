import SceneKit
import UIKit

/// Soft contact shadow under cars and people: a flat quad just above the
/// ground, multiplied over what's beneath it (dark in the middle, fading to
/// nothing at the rim). It's the ambient occlusion right under a chassis or
/// round a pair of feet, and it keeps every moving thing grounded where the
/// sun's shadow map doesn't reach (past the shadow distance, at night, in the
/// shade of a building). The sun's real shadow is drawn as well.
///
/// One shared texture and material; each quad is a single small draw.
enum ContactShadow {
    private static let material: SCNMaterial = {
        let size = 64
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size))
        let image = renderer.image { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: size, height: size))
            let colors = [UIColor(white: 0.42, alpha: 1).cgColor, UIColor(white: 0.62, alpha: 1).cgColor,
                          UIColor(white: 1, alpha: 1).cgColor] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceGray(), colors: colors,
                                         locations: [0, 0.45, 1]) {
                let center = CGPoint(x: CGFloat(size) / 2, y: CGFloat(size) / 2)
                context.cgContext.drawRadialGradient(gradient, startCenter: center, startRadius: 0,
                                                     endCenter: center, endRadius: CGFloat(size) / 2 - 1,
                                                     options: [])
            }
        }
        let material = SCNMaterial()
        material.name = "contactShadow"
        material.lightingModel = .constant
        material.diffuse.contents = image
        material.diffuse.mipFilter = .linear
        material.blendMode = .multiply
        material.writesToDepthBuffer = false
        material.readsFromDepthBuffer = true
        material.isDoubleSided = false
        return material
    }()

    /// A shadow `width` × `length` metres, lying flat at `height` above the
    /// parent's origin (its ground point).
    static func make(width: Float, length: Float, height: Float = 0.025) -> SCNNode {
        let plane = SCNPlane(width: CGFloat(width), height: CGFloat(length))
        plane.firstMaterial = material
        let node = SCNNode(geometry: plane)
        node.name = "contactShadow"
        node.simdEulerAngles = SIMD3<Float>(-Float.pi / 2, 0, 0)
        node.simdPosition = SIMD3<Float>(0, height, 0)
        node.castsShadow = false
        node.renderingOrder = 5
        return node
    }
}
