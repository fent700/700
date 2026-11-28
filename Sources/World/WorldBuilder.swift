import SceneKit
import UIKit
import simd

/// Factory functions for world geometry and colliders.
enum WorldBuilder {

    // MARK: - Materials

    static func pbrMaterial(_ color: UIColor, roughness: CGFloat = 0.6, metalness: CGFloat = 0) -> SCNMaterial {
        let material = SCNMaterial()
        material.lightingModel = .physicallyBased
        material.diffuse.contents = color
        material.roughness.contents = NSNumber(value: Double(roughness))
        material.metalness.contents = NSNumber(value: Double(metalness))
        return material
    }

    // Lighting, sky, haze and IBL live in Sources/Rendering/EnvironmentController.swift.

    // MARK: - Ground

    /// Visual ground. Collision lives on `makeGroundCollider`.
    static func makeGround(size: CGFloat) -> SCNNode {
        let plane = SCNPlane(width: size, height: size)
        plane.firstMaterial = pbrMaterial(UIColor(white: 0.32, alpha: 1), roughness: 0.95)

        let node = SCNNode(geometry: plane)
        node.name = "Ground"
        // SCNPlane is vertical (XY) by default; lay it flat on XZ.
        node.simdEulerAngles = SIMD3<Float>(-Float.pi / 2, 0, 0)
        node.castsShadow = false
        return node
    }

    /// Invisible static slab whose top face sits at y = 0.
    static func makeGroundCollider(size: CGFloat) -> SCNNode {
        let thickness: CGFloat = 1
        let shape = SCNPhysicsShape(geometry: SCNBox(width: size, height: thickness, length: size, chamferRadius: 0),
                                    options: nil)
        let body = SCNPhysicsBody(type: .static, shape: shape)
        body.friction = 0.9
        body.restitution = 0
        body.categoryBitMask = PhysicsCategory.world
        body.collisionBitMask = PhysicsCategory.all

        let node = SCNNode()
        node.name = "GroundCollider"
        node.simdPosition = SIMD3<Float>(0, -Float(thickness) / 2, 0)
        node.physicsBody = body
        return node
    }

    /// Invisible walls around the edge of the ground so nothing drives off the world.
    static func makeBoundaryWalls(size: CGFloat) -> SCNNode {
        let container = SCNNode()
        container.name = "BoundaryWalls"

        let half = Float(size) / 2
        let height: CGFloat = 6
        let thickness: CGFloat = 1
        let y = Float(height) / 2
        let walls: [(position: SIMD3<Float>, width: CGFloat, length: CGFloat)] = [
            (SIMD3<Float>(0, y, half), size, thickness),
            (SIMD3<Float>(0, y, -half), size, thickness),
            (SIMD3<Float>(half, y, 0), thickness, size),
            (SIMD3<Float>(-half, y, 0), thickness, size)
        ]

        for wall in walls {
            let shape = SCNPhysicsShape(geometry: SCNBox(width: wall.width, height: height, length: wall.length,
                                                         chamferRadius: 0),
                                        options: nil)
            let body = SCNPhysicsBody(type: .static, shape: shape)
            body.categoryBitMask = PhysicsCategory.world
            body.collisionBitMask = PhysicsCategory.all

            let node = SCNNode()
            node.simdPosition = wall.position
            node.physicsBody = body
            container.addChildNode(node)
        }
        return container
    }

    // MARK: - Test geometry

    /// One cube on the ground, shaded by the custom Metal program in
    /// Sources/Shaders/TestBlock.metal. Kinematic so it can spin and still collide.
    static func makeTestBlock(size: CGFloat) -> SCNNode {
        let box = SCNBox(width: size, height: size, length: size, chamferRadius: size * 0.04)
        box.firstMaterial = MetalShaders.makeTestBlockMaterial()

        let node = SCNNode(geometry: box)
        node.name = "TestBlock"
        node.simdPosition = SIMD3<Float>(0, Float(size) / 2, 0)
        node.castsShadow = true

        let shape = SCNPhysicsShape(geometry: SCNBox(width: size, height: size, length: size, chamferRadius: 0),
                                    options: nil)
        let body = SCNPhysicsBody(type: .kinematic, shape: shape)
        body.categoryBitMask = PhysicsCategory.world
        body.collisionBitMask = PhysicsCategory.all
        node.physicsBody = body
        return node
    }
}
