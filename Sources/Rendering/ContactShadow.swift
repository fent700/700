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
        let format = UIGraphicsImageRendererFormat()
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format)
        let image = renderer.image { context in
            let colors = [UIColor(white: 0, alpha: 0.55).cgColor, UIColor(white: 0, alpha: 0.3).cgColor,
                          UIColor(white: 0, alpha: 0).cgColor] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors,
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
        material.blendMode = .alpha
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

/// The player's contact shadow: kept on the ground under her (a ray down each
/// frame, tilted to the surface), shrinking and fading as she leaves the
/// ground, and faint in direct sun where the real shadow does the work. As a
/// child of her body it jumped with her and cut through kerbs and planters.
final class GroundedShadow {
    let node: SCNNode
    private let plane: SCNNode

    init(scene: SCNScene, size: Float) {
        node = SCNNode()
        node.name = "playerContactShadow"
        plane = ContactShadow.make(width: size, length: size, height: 0)
        node.addChildNode(plane)
        node.isHidden = true
        scene.rootNode.addChildNode(node)
    }

    /// `feet`: the bottom of the character; `sun` 0 … 1 (direct sunlight on screen).
    func update(feet: SIMD3<Float>, visible: Bool, sun: Float, physicsWorld: SCNPhysicsWorld) {
        guard visible else {
            if !node.isHidden { node.isHidden = true }
            return
        }
        let from = feet + SIMD3<Float>(0, 0.4, 0)
        let to = feet - SIMD3<Float>(0, 2.5, 0)
        let hits = physicsWorld.rayTestWithSegment(
            from: SCNVector3(from), to: SCNVector3(to),
            options: [.collisionBitMask: PhysicsCategory.world | PhysicsCategory.vehicle,
                      .searchMode: SCNPhysicsWorld.TestSearchMode.closest.rawValue])
        guard let hit = hits.first else {
            if !node.isHidden { node.isHidden = true }
            return
        }
        let ground = SIMD3<Float>(hit.worldCoordinates)
        var normal = SIMD3<Float>(hit.worldNormal)
        normal = simd_length(normal) > 0.1 ? simd_normalize(normal) : SIMD3<Float>(0, 1, 0)
        // Only on fairly flat ground (not up the side of a planter or a car).
        let height = max(feet.y - ground.y, 0)
        let fade = (1 - min(height / 1.1, 1)) * min(max((normal.y - 0.55) / 0.3, 0), 1)
        let strength = fade * (1 - 0.6 * min(max(sun, 0), 1))
        if strength < 0.02 {
            if !node.isHidden { node.isHidden = true }
            return
        }
        if node.isHidden { node.isHidden = false }
        node.simdPosition = ground + normal * 0.02
        node.simdOrientation = simd_quatf(from: SIMD3<Float>(0, 1, 0), to: normal)
        let scale = 1 - 0.35 * min(height / 1.1, 1)
        node.simdScale = SIMD3<Float>(scale, 1, scale)
        node.opacity = CGFloat(strength)
    }
}
