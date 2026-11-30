import SceneKit
import UIKit
import simd

/// The on-foot character: a dynamic capsule collider with a simple visual.
///
/// `node` carries the physics body and never rotates (angular motion is locked).
/// Below it: `visual` turns to face the movement direction, and `leanNode`
/// (pivoting at the feet) banks into turns and leans with acceleration. The
/// visor marks the front (local +Z).
///
/// A character with a `CharacterRig` (Lucia) is animated joint by joint
/// procedurally: walk / jog / sprint / idle / air, head look, weapon poses;
/// the held weapon (`HeldProps`) follows her right hand.
///
/// Secondary motion (clip-based characters):
/// - procedural walk when the model has no walk / run clips: step cadence
///   matched to ground speed (≈ 1.5 → 3 steps/s), bob and sway that grow with speed
/// - `footstepBob` for the camera's subtle footstep micro-bob, in step with the walk
/// - head (and a little of the upper spine) turn toward where the camera looks,
///   through world-space orientation constraints on the rig's bones, so it
///   works whatever the bones' local axes are (skipped if the rig has no head bone)
/// - scripted moves (no physics) for climbing into and out of cars
final class PlayerAvatar {
    let node = SCNNode()
    private let visual = SCNNode()
    private let leanNode = SCNNode()
    /// Capsule + visor shown until (or unless) a character model is attached.
    private var placeholderParts: [SCNNode] = []
    private var animator: CharacterAnimator?
    private var rig: CharacterRig?
    private var held: [(kind: CharacterRig.Weapon, node: SCNNode)] = []
    /// What the character holds (set by the controller).
    var weapon: CharacterRig.Weapon = .none
    var hasWeapons: Bool { !held.isEmpty }
    /// One-off upper-body action (punch, slash, carjack pull, slim jim) and its progress.
    var action: CharacterRig.Action = .none
    var actionPhase: Float = 0
    /// 0 standing … 1 sitting (see `CharacterRig.Input.sit`).
    var sit: Float = 0
    /// Pistol kick (set to 1 on a shot; decays here) and aim pitch.
    var recoil: Float = 0
    var aimPitch: Float = 0
    /// The thin steel strip for breaking into parked cars (shown during `.slimJim`).
    private var slimJim: SCNNode?
    /// The attached model, bobbed procedurally when it has no walk/run clips.
    private var model: SCNNode?
    private var proceduralWalk = false
    private var walkPhase: Float = 0
    private var bobAmount: Float = 0
    private var roll: Float = 0
    private var pitch: Float = 0
    private let look = LookState()

    let radius: Float = 0.35
    let height: Float = 1.8
    var halfHeight: Float { height / 2 }
    let mass: CGFloat = 80

    /// Vertical (y) and sideways (x) camera offset for the footstep micro-bob, metres.
    private(set) var footstepBob = SIMD2<Float>(0, 0)

    /// Shared with the bone constraints (render thread only).
    private final class LookState {
        var spineYaw: Float = 0
        var headYaw: Float = 0
    }

    init() {
        node.name = "Player"

        let capsule = SCNCapsule(capRadius: CGFloat(radius), height: CGFloat(height))
        capsule.firstMaterial = WorldBuilder.pbrMaterial(UIColor(red: 0.2, green: 0.55, blue: 0.95, alpha: 1),
                                                         roughness: 0.5)
        let capsuleNode = SCNNode(geometry: capsule)
        capsuleNode.simdPosition = SIMD3<Float>(0, halfHeight, 0)
        leanNode.addChildNode(capsuleNode)

        let visor = SCNNode(geometry: SCNBox(width: 0.42, height: 0.14, length: 0.16, chamferRadius: 0.05))
        visor.geometry?.firstMaterial = WorldBuilder.pbrMaterial(UIColor(white: 0.08, alpha: 1),
                                                                 roughness: 0.2, metalness: 0.6)
        visor.simdPosition = SIMD3<Float>(0, halfHeight + 0.55, radius - 0.04)
        leanNode.addChildNode(visor)
        placeholderParts = [capsuleNode, visor]

        // Lean pivots at the feet.
        leanNode.simdPosition = SIMD3<Float>(0, -halfHeight, 0)
        visual.addChildNode(leanNode)
        leanNode.addChildNode(ContactShadow.make(width: 0.95, length: 0.95, height: 0.03))
        node.addChildNode(visual)
        node.physicsBody = makeBody()
    }

    /// Replaces the placeholder capsule with a rigged character model. The model's
    /// feet are placed at the bottom of the collision capsule.
    func attach(_ character: CharacterAsset) {
        placeholderParts.forEach { $0.removeFromParentNode() }
        placeholderParts = []

        let model = character.node
        model.simdPosition = .zero
        model.enumerateHierarchy { child, _ in child.castsShadow = true }
        LightCategory.markNightLit(model)
        leanNode.addChildNode(model)
        self.model = model
        if let rig = character.rig {
            self.rig = rig
            proceduralWalk = false
            return
        }
        animator = CharacterAnimator(asset: character)
        proceduralWalk = (character.clips[.walk] ?? []).isEmpty && (character.clips[.jog] ?? []).isEmpty
        installLookConstraints(in: model)
    }

    /// Adds the held props (hidden until equipped). Only for rigged characters.
    func attachWeapons(pistol: SCNNode?, knife: SCNNode?) {
        guard rig != nil, let model else { return }
        for (kind, prototype) in [(CharacterRig.Weapon.pistol, pistol), (.knife, knife)] {
            guard let prototype else { continue }
            let node = prototype.clone()
            node.isHidden = true
            model.addChildNode(node)
            held.append((kind, node))
        }
        let strip = SCNNode(geometry: SCNBox(width: 0.028, height: 0.003, length: 0.6, chamferRadius: 0.001))
        let steel = SCNMaterial()
        steel.lightingModel = .physicallyBased
        steel.diffuse.contents = UIColor(white: 0.62, alpha: 1)
        steel.metalness.contents = 0.9
        steel.roughness.contents = 0.3
        strip.geometry?.firstMaterial = steel
        strip.name = "slimJim"
        strip.isHidden = true
        model.addChildNode(strip)
        slimJim = strip
    }

    /// World position of the right hand (muzzle / blade origin), if rigged.
    var rightHandWorldPosition: SIMD3<Float>? {
        guard let rig, let model else { return nil }
        return model.presentation.simdConvertPosition(rig.position(of: rig.arms[1].end), to: nil)
    }

    /// Drives the locomotion blend (or the procedural walk) and the footstep bob.
    func updateAnimation(groundSpeed: Float, isSprinting: Bool, isGrounded: Bool, deltaTime: Float) {
        animator?.update(groundSpeed: groundSpeed, isSprinting: isSprinting,
                         isGrounded: isGrounded, deltaTime: deltaTime)
        updateWalkCycle(groundSpeed: groundSpeed, isGrounded: isGrounded, deltaTime: deltaTime)
        guard let rig else { return }
        var rigInput = CharacterRig.Input(speed: groundSpeed, grounded: isGrounded, verticalSpeed: 0,
                                          lookYaw: look.headYaw + look.spineYaw, weapon: weapon, deltaTime: deltaTime)
        rigInput.action = action
        rigInput.actionPhase = actionPhase
        rigInput.sit = sit
        rigInput.recoil = recoil
        rigInput.aimPitch = aimPitch
        rig.update(rigInput)
        recoil *= exp(-deltaTime * 11)
        if let slimJim {
            let working = action == .slimJim
            if slimJim.isHidden == working { slimJim.isHidden = !working }
            if working {
                let hand = rig.position(of: rig.arms[1].end)
                let elbow = rig.position(of: rig.arms[1].mid)
                let forearm = simd_normalize(hand - elbow + SIMD3<Float>(0, 0, 1e-5))
                // Gripped at the top, the strip runs down from the fist into the door seal.
                let down = simd_normalize(forearm * 0.35 + SIMD3<Float>(0, -1, 0))
                slimJim.simdPosition = hand + forearm * 0.06 + down * 0.26
                var side = simd_cross(forearm, down)
                side = simd_length(side) > 1e-3 ? simd_normalize(side) : SIMD3<Float>(1, 0, 0)
                slimJim.simdOrientation = simd_quatf(simd_float3x3(side, simd_cross(down, side), down))
            }
        }
        if !held.isEmpty {
            let hand = rig.position(of: rig.arms[1].end)
            let elbow = rig.position(of: rig.arms[1].mid)
            for item in held {
                let visible = item.kind == weapon
                if item.node.isHidden == visible { item.node.isHidden = !visible }
                guard visible else { continue }
                HeldProps.place(item.node, kind: item.kind == .pistol ? .pistol : .knife, hand: hand, elbow: elbow)
            }
        }
    }

    /// Step cadence from speed (≈ 1.5 steps/s strolling, ≈ 3 sprinting): drives the
    /// procedural walk for models without clips, and the camera bob either way.
    private func updateWalkCycle(groundSpeed: Float, isGrounded: Bool, deltaTime: Float) {
        let target: Float = isGrounded ? min(groundSpeed / 6, 1) : 0
        bobAmount += (target - bobAmount) * smoothingFactor(8, deltaTime)
        let stepsPerSecond = 1.45 + 0.27 * groundSpeed
        // One phase cycle (2π) = two steps.
        walkPhase = (walkPhase + deltaTime * stepsPerSecond * Float.pi).truncatingRemainder(dividingBy: 2 * Float.pi)
        let moving = bobAmount > 0.02
        footstepBob = moving
            ? SIMD2<Float>(sin(walkPhase) * 0.012 * bobAmount, -abs(sin(walkPhase)) * 0.045 * bobAmount)
            : .zero

        guard proceduralWalk, let model else { return }
        let bob = abs(sin(walkPhase)) * (0.035 + 0.04 * bobAmount) * bobAmount
        model.simdPosition = SIMD3<Float>(0, bob, 0)
        model.simdEulerAngles = SIMD3<Float>(0.05 * bobAmount, sin(walkPhase) * 0.03 * bobAmount,
                                             sin(walkPhase) * 0.045 * bobAmount)
    }

    /// Rotates the visual to face `heading` (radians about +Y; 0 faces +Z).
    func setHeading(_ heading: Float) {
        visual.simdEulerAngles = SIMD3<Float>(0, heading, 0)
    }

    /// Whole-body lean from the feet: `roll` > 0 tips toward the character's
    /// right, `pitch` > 0 leans forward. Smoothed here.
    func setLean(roll targetRoll: Float, pitch targetPitch: Float, deltaTime: Float) {
        roll += (targetRoll - roll) * smoothingFactor(8, deltaTime)
        pitch += (targetPitch - pitch) * smoothingFactor(6, deltaTime)
        leanNode.simdOrientation = simd_quatf(angle: pitch, axis: SIMD3<Float>(1, 0, 0))
            * simd_quatf(angle: roll, axis: SIMD3<Float>(0, 0, 1))
    }

    /// Head-turn toward the camera's view (radians relative to the body; clamped).
    func setLook(yaw: Float, deltaTime: Float) {
        let target = abs(yaw) > 1.95 ? 0 : clamp(yaw, -1.2 ... 1.2)        // never past the shoulder
        let blended = look.headYaw + look.spineYaw
        let next = blended + (target - blended) * smoothingFactor(5, deltaTime)
        look.spineYaw = next * 0.35
        look.headYaw = next * 0.65
    }

    // MARK: - Physics on / off

    /// Hides the character and removes it from the physics simulation (e.g. while driving).
    func deactivate() {
        node.physicsBody = nil
        node.isHidden = true
        visual.opacity = 1
    }

    /// Places the character at `position` and puts it back into the simulation.
    func activate(at position: SIMD3<Float>) {
        node.physicsBody = nil
        node.simdOrientation = simd_quatf(angle: 0, axis: SIMD3<Float>(0, 1, 0))
        isRagdoll = false
        node.simdWorldPosition = position
        node.isHidden = false
        visual.opacity = 1
        node.physicsBody = makeBody()
    }

    /// Takes the character out of physics and shows it, for a scripted move
    /// (stepping into / out of a car). Position it with `setScriptedPosition`.
    func beginScriptedMove(at position: SIMD3<Float>, opacity: CGFloat) {
        node.physicsBody = nil
        node.simdWorldPosition = position
        node.isHidden = false
        visual.opacity = opacity
    }

    func setScriptedPosition(_ position: SIMD3<Float>, opacity: CGFloat) {
        node.simdWorldPosition = position
        visual.opacity = opacity
    }

    var worldPosition: SIMD3<Float> { node.presentation.simdWorldPosition }

    // MARK: - Ragdoll

    private(set) var isRagdoll = false

    /// Knocked off her feet: the capsule becomes a free, tumbling rigid body (it
    /// can roll, bounce off cars and slide), the arms flail and the legs fold.
    func beginRagdoll(velocity: SIMD3<Float>, spin: SIMD3<Float>) {
        let position = node.presentation.simdWorldPosition
        let orientation = node.presentation.simdOrientation
        node.physicsBody = nil
        node.simdWorldPosition = position
        node.simdOrientation = orientation
        let body = makeBody()
        body.angularVelocityFactor = SCNVector3(x: 1, y: 1, z: 1)
        body.angularDamping = 0.35
        body.damping = 0.08
        body.friction = 0.75
        body.rollingFriction = 0.08
        body.restitution = 0.15
        body.collisionBitMask = PhysicsCategory.world | PhysicsCategory.vehicle
        node.physicsBody = body
        body.velocity = SCNVector3(velocity)
        let rate = simd_length(spin)
        if rate > 1e-3 {
            let axis = spin / rate
            body.angularVelocity = SCNVector4(x: axis.x, y: axis.y, z: axis.z, w: rate)
        }
        isRagdoll = true
        action = .limp
        actionPhase = 0
    }

    /// Speeds of the tumbling body (m/s, rad/s).
    var ragdollMotion: (linear: Float, angular: Float) {
        guard let body = node.physicsBody else { return (0, 0) }
        let v = body.velocity, w = body.angularVelocity
        return (simd_length(SIMD3<Float>(v.x, v.y, v.z)), abs(w.w))
    }

    /// Stops the simulation where she lies; returns her centre, the lying
    /// orientation and the heading to stand up facing.
    func freezeRagdoll() -> (position: SIMD3<Float>, orientation: simd_quatf, heading: Float) {
        let presentation = node.presentation
        let position = presentation.simdWorldPosition
        let world = presentation.simdOrientation * visual.simdOrientation
        // Stand up facing along the body (toward the head), whatever way she landed.
        var along = world.act(SIMD3<Float>(0, 1, 0))
        along.y = 0
        if simd_length(along) < 0.2 { along = world.act(SIMD3<Float>(0, 0, 1)); along.y = 0 }
        let heading = simd_length(along) > 0.05 ? atan2(along.x, along.z) : 0
        // Same world pose, with the yaw moved into `visual`: node · yaw(h) = world.
        setHeading(heading)
        let orientation = world * simd_quatf(angle: -heading, axis: SIMD3<Float>(0, 1, 0))
        node.physicsBody = nil
        node.simdWorldPosition = position
        node.simdOrientation = orientation
        isRagdoll = false
        return (position, orientation, heading)
    }

    /// Scripted pose while standing back up (no physics).
    func setScriptedTransform(position: SIMD3<Float>, orientation: simd_quatf) {
        node.simdWorldPosition = position
        node.simdOrientation = orientation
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

    // MARK: - Head look

    /// Finds the head and upper-spine bones by name and adds world-space twist
    /// constraints (applied after the animation, about world up).
    private func installLookConstraints(in model: SCNNode) {
        var head: SCNNode?
        var spine: SCNNode?
        var spineRank = -1
        model.enumerateHierarchy { node, _ in
            guard let name = node.name?.lowercased(), node.geometry == nil else { return }
            if name.contains("end") || name.contains("top") || name.contains("eye") { return }
            if head == nil, name.hasSuffix("head") || name == "head" || name.hasSuffix(":head") || name.hasSuffix("_head") {
                head = node
            }
            // Prefer the highest spine segment (spine2 > spine1 > spine), or the chest.
            if name.contains("spine") || name.contains("chest") {
                let rank = name.contains("chest") ? 9 : (Int(String(name.last ?? "0")) ?? 0)
                if rank > spineRank {
                    spineRank = rank
                    spine = node
                }
            }
        }
        let state = look
        func twist(_ yaw: @escaping () -> Float) -> SCNTransformConstraint {
            SCNTransformConstraint.orientationConstraint(inWorldSpace: true) { _, orientation in
                let angle = yaw()
                guard abs(angle) > 0.0005 else { return orientation }
                let current = simd_quatf(ix: orientation.x, iy: orientation.y, iz: orientation.z, r: orientation.w)
                let turned = simd_quatf(angle: angle, axis: SIMD3<Float>(0, 1, 0)) * current
                return SCNQuaternion(x: turned.imag.x, y: turned.imag.y, z: turned.imag.z, w: turned.real)
            }
        }
        if let spine {
            spine.constraints = (spine.constraints ?? []) + [twist { state.spineYaw }]
        }
        if let head {
            head.constraints = (head.constraints ?? []) + [twist { state.headYaw }]
        }
        #if DEBUG
        print("[Avatar] look constraints: head \(head?.name ?? "none"), spine \(spine?.name ?? "none")")
        #endif
    }
}
