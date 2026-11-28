import SceneKit
import UIKit
import simd

/// The on-foot character: a dynamic capsule collider with a simple visual.
///
/// `node` carries the physics body and never rotates (angular motion is locked);
/// the child `visual` node turns to face the movement direction. The visor marks
/// the front (local +Z).
final class PlayerAvatar {
    let node = SCNNode()
    private let visual = SCNNode()
    /// Capsule + visor shown until (or unless) a character model is attached.
    private var placeholderParts: [SCNNode] = []
    private var animator: CharacterAnimator?
    /// The attached model, bobbed procedurally when it has no walk/run clips.
    private var model: SCNNode?
    private var proceduralWalk = false
    private var walkPhase: Float = 0
    private var bobAmount: Float = 0

    let radius: Float = 0.35
    let height: Float = 1.8
    var halfHeight: Float { height / 2 }
    let mass: CGFloat = 80

    init() {
        node.name = "Player"

        let capsule = SCNCapsule(capRadius: CGFloat(radius), height: CGFloat(height))
        capsule.firstMaterial = WorldBuilder.pbrMaterial(UIColor(red: 0.2, green: 0.55, blue: 0.95, alpha: 1),
                                                         roughness: 0.5)
        let capsuleNode = SCNNode(geometry: capsule)
        visual.addChildNode(capsuleNode)

        let visor = SCNNode(geometry: SCNBox(width: 0.42, height: 0.14, length: 0.16, chamferRadius: 0.05))
        visor.geometry?.firstMaterial = WorldBuilder.pbrMaterial(UIColor(white: 0.08, alpha: 1),
                                                                 roughness: 0.2, metalness: 0.6)
        visor.simdPosition = SIMD3<Float>(0, 0.55, radius - 0.04)
        visual.addChildNode(visor)
        placeholderParts = [capsuleNode, visor]

        node.addChildNode(visual)
        node.physicsBody = makeBody()
    }

    /// Replaces the placeholder capsule with a rigged character model. The model's
    /// feet are placed at the bottom of the collision capsule.
    func attach(_ character: CharacterAsset) {
        placeholderParts.forEach { $0.removeFromParentNode() }
        placeholderParts = []

        let model = character.node
        model.simdPosition = SIMD3<Float>(0, -halfHeight, 0)
        model.enumerateHierarchy { child, _ in child.castsShadow = true }
        visual.addChildNode(model)
        self.model = model
        animator = CharacterAnimator(asset: character)
        proceduralWalk = (character.clips[.walk] ?? []).isEmpty
    }

    /// Drives idle / walk / sprint blending (no-op without a character model).
    func updateAnimation(groundSpeed: Float, isSprinting: Bool, isGrounded: Bool, deltaTime: Float) {
        animator?.update(groundSpeed: groundSpeed, isSprinting: isSprinting,
                         isGrounded: isGrounded, deltaTime: deltaTime)
        if proceduralWalk { updateProceduralWalk(groundSpeed: groundSpeed, isGrounded: isGrounded, deltaTime: deltaTime) }
    }

    /// Stand-in locomotion for models that only ship an idle clip: a step bob,
    /// a forward lean that grows with speed and a slight side-to-side sway.
    private func updateProceduralWalk(groundSpeed: Float, isGrounded: Bool, deltaTime: Float) {
        guard let model else { return }
        let target: Float = isGrounded ? min(groundSpeed / 6, 1) : 0
        bobAmount += (target - bobAmount) * smoothingFactor(8, deltaTime)
        // About 1.8 steps per second at walking pace, faster when sprinting.
        walkPhase = (walkPhase + deltaTime * (5 + groundSpeed * 1.6)).truncatingRemainder(dividingBy: 2 * Float.pi)
        let bob = abs(sin(walkPhase)) * 0.07 * bobAmount
        model.simdPosition = SIMD3<Float>(0, -halfHeight + bob, 0)
        model.simdEulerAngles = SIMD3<Float>(0.18 * bobAmount, 0, sin(walkPhase) * 0.05 * bobAmount)
    }

    /// Rotates the visual to face `heading` (radians about +Y; 0 faces +Z).
    func setHeading(_ heading: Float) {
        visual.simdEulerAngles = SIMD3<Float>(0, heading, 0)
    }

    /// Hides the character and removes it from the physics simulation (e.g. while driving).
    func deactivate() {
        node.physicsBody = nil
        node.isHidden = true
    }

    /// Places the character at `position` and puts it back into the simulation.
    func activate(at position: SIMD3<Float>) {
        node.physicsBody = nil
        node.simdWorldPosition = position
        node.isHidden = false
        node.physicsBody = makeBody()
    }

    private func makeBody() -> SCNPhysicsBody {
        let shape = SCNPhysicsShape(geometry: SCNCapsule(capRadius: CGFloat(radius), height: CGFloat(height)),
                                    options: nil)
        let body = SCNPhysicsBody(type: .dynamic, shape: shape)
        body.mass = mass
        body.friction = 0          // movement is velocity-driven; friction would stick to walls
        body.rollingFriction = 0
        body.restitution = 0
        body.damping = 0
        body.angularDamping = 1
        body.angularVelocityFactor = SCNVector3(x: 0, y: 0, z: 0)   // never tip over
        body.allowsResting = false
        body.categoryBitMask = PhysicsCategory.player
        // Pedestrians are kinematic capsules: you bump into them instead of walking through.
        body.collisionBitMask = PhysicsCategory.world | PhysicsCategory.vehicle | PhysicsCategory.pedestrian
        body.contactTestBitMask = 0
        return body
    }
}
