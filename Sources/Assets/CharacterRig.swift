import Foundation
import SceneKit
import simd

/// Procedural animation for a skinned humanoid whose joint names mean nothing
/// (Lucia's skeleton comes from a glTF conversion: 215 joints named `n98`,
/// `n98/n99`, …, and no animation clips).
///
/// **Finding the joints.** Joints are recognised by where they are, in
/// character space (feet at y = 0, facing +Z, left = +X):
/// - legs: from the lowest joints on each side, walk up the parent chain to the
///   ankle, then the first ancestor ≥ 15 % of the height away (knee), then the
///   next (hip). IK / helper joints parented straight to the root fail the
///   knee / hip height checks and are skipped.
/// - pelvis: the lowest common ancestor of both hips; body root: that of the
///   hips and the head.
/// - head: the common ancestor of every joint above 87 % of the height near the
///   centre line (face joints hang off it).
/// - spine: the chain from the body root up to the head.
/// - arms: the hand is the outermost joint with ≥ 4 finger chains; elbow and
///   shoulder are its first ancestors ≥ 10 % of the height apart; the
///   clavicle is whatever joins the shoulder to the spine.
///
/// **Posing.** Each frame every driven joint gets a character-space rotation Δ
/// relative to its rest pose (desired world rotation = Δ · rest), applied
/// top-down as `local = parentWorld⁻¹ · desired`. So nothing depends on how
/// the joint axes were authored, and undriven joints (roll bones, face, toes)
/// simply follow their parents.
///
/// **Gait.** Phase advances with cadence (step length grows with speed);
/// walk / jog / sprint parameter sets blend by speed: thigh swing, knee flexion
/// (big in swing, small in stance), feet kept flat in stance, pelvis drop that
/// keeps the stance foot on the ground plus a 2× bob, pelvis twist with spine
/// counter-twist, opposite arm swing with elbow flexion, forward lean. Idle
/// breathes and shifts weight; in the air the legs tuck. Arms come down from
/// the rest A / T pose to hang naturally; fingers curl into a relaxed hand.
/// Weapon poses (pistol two-handed aim, knife low guard) blend over the arms.
///
/// Foundation + SceneKit + simd only, so the CI renders can run it on macOS.
final class CharacterRig {
    struct Limb {
        let root: SCNNode   // thigh / upper arm
        let mid: SCNNode    // knee / elbow
        let end: SCNNode    // ankle / wrist
        let upperLength: Float
        let lowerLength: Float
    }

    enum Weapon: Int {
        case none, pistol, knife
    }

    /// One-off upper-body actions, blended over everything else (`actionPhase` 0 … 1).
    enum Action: Int {
        case none
        /// Right jab (unarmed).
        case punch
        /// Right-hand knife slash, high right to low left.
        case slash
        /// Both hands at a car door handle, then pulling back (carjack).
        case pull
        /// Right hand works a slim jim down the window seal, left hand braced on the roof.
        case slimJim
        /// Ragdoll: arms thrown out and flailing (`actionPhase` = seconds).
        case limp
        /// Pushing up off the ground.
        case getUp
        /// Hands raised (arrest).
        case handsUp
    }

    /// Per-frame input.
    struct Input {
        var speed: Float = 0            // ground speed, m/s
        var grounded = true
        var verticalSpeed: Float = 0
        var lookYaw: Float = 0          // head / spine turn toward the camera, radians (+ = left)
        var weapon: Weapon = .none
        var action: Action = .none
        var actionPhase: Float = 0
        /// 0 standing … 1 seated (bench, waking up after WASTED): thighs level,
        /// shins down, forearms on the thighs, a slump forward.
        var sit: Float = 0
        /// Pistol recoil kick, 0 … 1 (decays in the caller).
        var recoil: Float = 0
        /// Pistol aim pitch, radians (+ = up).
        var aimPitch: Float = 0
        var deltaTime: Float = 1.0 / 30
    }

    let space: SCNNode
    let height: Float
    let bodyRoot: SCNNode
    let pelvis: SCNNode
    let spine: [SCNNode]          // body root (exclusive) → head (exclusive), bottom to top
    let head: SCNNode
    let legs: [Limb]              // [left, right]
    let arms: [Limb]              // [left, right]
    let clavicles: [SCNNode?]
    let fingers: [[(node: SCNNode, isThumb: Bool, depth: Int)]]
    let toes: [SCNNode?]
    /// True if the toes point toward −Z: rotate the model 180° and discover again.
    let facesBackward: Bool

    /// Joints in parent-before-child order with their rest data.
    private var driven: [SCNNode] = []
    private var restLocal: [ObjectIdentifier: simd_quatf] = [:]
    private var restWorld: [ObjectIdentifier: simd_quatf] = [:]
    private var delta: [ObjectIdentifier: simd_quatf] = [:]
    private let bodyRootRestPosition: SIMD3<Float>
    /// Character-space offset → body root's parent space.
    private let bodyRootOffsetMatrix: simd_float3x3
    private var armHang: [simd_quatf] = []
    private var armRestDirection: [SIMD3<Float>] = []
    private var fingerCurlAxis: [ObjectIdentifier: SIMD3<Float>] = [:]

    // Animation state.
    private(set) var phase: Float = 0
    private var time: Float = 0
    private var smoothedSpeed: Float = 0
    private var airBlend: Float = 0
    private var weaponBlend: [Float] = [0, 0, 0]
    private var actionBlend: Float = 0
    private var currentWorld: [ObjectIdentifier: simd_quatf] = [:]

    /// Summary for logs.
    var report: String {
        func n(_ node: SCNNode?) -> String { node?.name ?? "nil" }
        return "height \(String(format: "%.2f", height)) root \(n(bodyRoot)) pelvis \(n(pelvis)) spine \(spine.count) head \(n(head))"
            + " L leg \(n(legs[0].root))/\(n(legs[0].mid))/\(n(legs[0].end)) R leg \(n(legs[1].root))/\(n(legs[1].mid))/\(n(legs[1].end))"
            + " L arm \(n(arms[0].root))/\(n(arms[0].mid))/\(n(arms[0].end)) R arm \(n(arms[1].root))/\(n(arms[1].mid))/\(n(arms[1].end))"
            + " fingers \(fingers[0].count)/\(fingers[1].count)"
    }

    // MARK: - Discovery

    /// Receives a line when discovery fails, saying which step.
    nonisolated(unsafe) static var log: ((String) -> Void)? = { print("[CharacterRig] " + $0) }

    /// Finds the rig under `model`, measured in `space` (character space: feet on
    /// y = 0, facing +Z, `height` = skinned height). Returns nil if no plausible
    /// humanoid is found. Thresholds are fractions of `height` above the floor,
    /// not of the joint span: helper joints can sit far outside the body (Lucia's
    /// hair anchors are 20 cm below the floor).
    static func discover(in model: SCNNode, space: SCNNode, height: Float) -> CharacterRig? {
        var bones: [SCNNode] = []
        var seen = Set<ObjectIdentifier>()
        model.enumerateHierarchy { node, _ in
            guard let skinner = node.skinner else { return }
            for bone in skinner.bones where seen.insert(ObjectIdentifier(bone)).inserted { bones.append(bone) }
        }
        guard bones.count >= 15 else { return nil }
        return CharacterRig(bones: bones, space: space, height: height)
    }

    private init?(bones: [SCNNode], space: SCNNode, height measuredHeight: Float) {
        self.space = space
        let ids = Set(bones.map { ObjectIdentifier($0) })
        func position(_ node: SCNNode) -> SIMD3<Float> { node.simdConvertPosition(.zero, to: space) }
        var pos: [ObjectIdentifier: SIMD3<Float>] = [:]
        for bone in bones { pos[ObjectIdentifier(bone)] = position(bone) }
        func p(_ node: SCNNode) -> SIMD3<Float> { pos[ObjectIdentifier(node)] ?? position(node) }
        func ancestors(_ node: SCNNode) -> [SCNNode] {
            var list: [SCNNode] = []
            var current = node.parent
            while let c = current {
                list.append(c)
                current = c.parent
            }
            return list
        }
        func isBone(_ node: SCNNode) -> Bool { ids.contains(ObjectIdentifier(node)) }
        func firstAncestor(of node: SCNNode, fartherThan distance: Float) -> SCNNode? {
            let origin = p(node)
            return ancestors(node).first { isBone($0) && simd_distance(p($0), origin) >= distance }
        }
        func lca(_ a: SCNNode, _ b: SCNNode) -> SCNNode? {
            let chainA = [a] + ancestors(a)
            let setB = Set(([b] + ancestors(b)).map { ObjectIdentifier($0) })
            return chainA.first { setB.contains(ObjectIdentifier($0)) }
        }

        let H = max(measuredHeight, 0.1)
        let minY: Float = 0
        let span = H
        height = H

        // Legs.
        func findLeg(side: Float) -> (Limb, SCNNode?)? {
            let low = bones.filter { p($0).y < minY + 0.12 * span && p($0).x * side > 0.01 * H }
                .sorted { p($0).y < p($1).y }
            for candidate in low {
                let chain = [candidate] + ancestors(candidate)
                guard let ankle = chain.first(where: { isBone($0) && p($0).y > minY + 0.025 * span
                                                     && p($0).y < minY + 0.14 * span }),
                      let knee = firstAncestor(of: ankle, fartherThan: 0.15 * H),
                      p(knee).y > minY + 0.18 * span, p(knee).y < minY + 0.4 * span,
                      let hip = firstAncestor(of: knee, fartherThan: 0.15 * H),
                      p(hip).y > minY + 0.4 * span, p(hip).y < minY + 0.62 * span else { continue }
                // Toes: the joint just below the ankle on the way to the lowest joint.
                let below = chain.prefix { $0 !== ankle }
                let toe = below.last
                return (Limb(root: hip, mid: knee, end: ankle, upperLength: simd_distance(p(hip), p(knee)),
                             lowerLength: simd_distance(p(knee), p(ankle))), toe)
            }
            return nil
        }
        guard let left = findLeg(side: 1), let right = findLeg(side: -1) else {
            CharacterRig.log?("no legs found (\(bones.count) joints, height \(H))")
            return nil
        }
        legs = [left.0, right.0]
        toes = [left.1, right.1]
        var forward: Float = 0
        for (leg, toe) in [left, right] {
            if let toe { forward += p(toe).z - p(leg.end).z }
        }
        facesBackward = forward < 0
        guard let pelvisNode = lca(left.0.root, right.0.root) else {
            CharacterRig.log?("hips have no common ancestor")
            return nil
        }
        pelvis = pelvisNode

        // Head.
        // Skip helper / IK joints hanging straight off the root (they'd drag the common ancestor down).
        let highCentral = bones.filter {
            p($0).y > minY + 0.885 * span && abs(p($0).x) < 0.06 * H && ancestors($0).filter(isBone).count >= 4
        }
        guard var headNode = highCentral.first else {
            CharacterRig.log?("no head joints")
            return nil
        }
        for bone in highCentral.dropFirst() { headNode = lca(headNode, bone) ?? headNode }
        // If the common ancestor is far below (e.g. hair hangs off the neck), step up toward the face.
        if p(headNode).y < minY + 0.8 * span, let top = highCentral.min(by: { p($0).y < p($1).y }) {
            headNode = ([top] + ancestors(top)).first { isBone($0) && p($0).y < minY + 0.93 * span } ?? top
        }
        head = headNode
        guard let root = lca(pelvisNode, headNode) else {
            CharacterRig.log?("pelvis and head have no common ancestor")
            return nil
        }
        bodyRoot = root

        // Spine: body root → head, exclusive.
        var chain: [SCNNode] = []
        var cursor = headNode.parent
        while let c = cursor, c !== root {
            if isBone(c) { chain.append(c) }
            cursor = c.parent
        }
        spine = chain.reversed()
        let spineSet = Set(spine.map { ObjectIdentifier($0) } + [ObjectIdentifier(root), ObjectIdentifier(headNode)])

        // Arms.
        func thumbBase(hand: SCNNode, armDirection: SIMD3<Float>) -> SCNNode? {
            var best: SCNNode?
            var bestScore = -Float.greatestFiniteMagnitude
            for base in hand.childNodes where isBone(base) && !base.childNodes.isEmpty
                && simd_distance(p(base), p(hand)) < 0.06 * H {
                var tip = base
                while let next = tip.childNodes.first(where: isBone) { tip = next }
                let d = simd_normalize(p(tip) - p(base) + SIMD3<Float>(0, 0, 1e-5))
                let score = d.z - simd_dot(d, armDirection)
                if score > bestScore { bestScore = score; best = base }
            }
            return best
        }
        func findArm(side: Float) -> (Limb, SCNNode?, [(SCNNode, Bool, Int)])? {
            let candidates = bones.filter { bone in
                p(bone).x * side > 0.12 * H && bone.childNodes.filter { isBone($0) && !$0.childNodes.isEmpty }.count >= 3
            }.sorted { abs(p($0).x) > abs(p($1).x) }
            for hand in candidates {
                guard let elbow = firstAncestor(of: hand, fartherThan: 0.1 * H),
                      let shoulder = firstAncestor(of: elbow, fartherThan: 0.1 * H),
                      p(shoulder).y > minY + 0.65 * span else { continue }
                var clavicle: SCNNode?
                var walk: SCNNode? = shoulder
                while let w = walk, let parent = w.parent {
                    if spineSet.contains(ObjectIdentifier(parent)) {
                        clavicle = w === shoulder ? nil : w
                        break
                    }
                    walk = parent
                }
                // Finger chains: hand's bone children with descendants.
                let armDirection = simd_normalize(p(hand) - p(elbow))
                var fingerList: [(SCNNode, Bool, Int)] = []
                // Fingers start right at the hand; prop / weapon attach joints sit further off.
                for base in hand.childNodes where isBone(base) && !base.childNodes.isEmpty
                    && simd_distance(p(base), p(hand)) < 0.06 * H {
                    var tip = base
                    while let next = tip.childNodes.first(where: isBone) { tip = next }
                    let direction = simd_normalize(p(tip) - p(base) + SIMD3<Float>(0, 0, 1e-5))
                    // The thumb points most forward (+Z) relative to the arm.
                    let isThumb = base === thumbBase(hand: hand, armDirection: armDirection)
                    _ = direction
                    var depth = 0
                    var node: SCNNode? = base
                    while let n = node, isBone(n) {
                        fingerList.append((n, isThumb, depth))
                        depth += 1
                        node = n.childNodes.first(where: isBone)
                    }
                }
                return (Limb(root: shoulder, mid: elbow, end: hand, upperLength: simd_distance(p(shoulder), p(elbow)),
                             lowerLength: simd_distance(p(elbow), p(hand))), clavicle, fingerList)
            }
            return nil
        }
        guard let leftArm = findArm(side: 1), let rightArm = findArm(side: -1) else {
            CharacterRig.log?("arms not found (left \(findArm(side: 1) != nil), right \(findArm(side: -1) != nil))")
            return nil
        }
        arms = [leftArm.0, rightArm.0]
        clavicles = [leftArm.1, rightArm.1]
        fingers = [leftArm.2.map { (node: $0.0, isThumb: $0.1, depth: $0.2) },
                   rightArm.2.map { (node: $0.0, isThumb: $0.1, depth: $0.2) }]

        // Driven joints, parent before child.
        var list: [SCNNode] = [root, pelvisNode] + spine + [headNode]
        for side in 0..<2 {
            if let clavicle = clavicles[side] { list.append(clavicle) }
            list += [arms[side].root, arms[side].mid, arms[side].end]
            list += fingers[side].map { $0.node }
            list += [legs[side].root, legs[side].mid, legs[side].end]
            if let toe = toes[side] { list.append(toe) }
        }
        var unique: [SCNNode] = []
        var added = Set<ObjectIdentifier>()
        for node in list where added.insert(ObjectIdentifier(node)).inserted { unique.append(node) }
        // Topological order (depth from root).
        func depth(_ node: SCNNode) -> Int { ancestors(node).count }
        driven = unique.sorted { depth($0) < depth($1) }

        let spaceInverse = simd_inverse(CharacterRig.worldRotation(space))
        for node in driven {
            restLocal[ObjectIdentifier(node)] = node.simdOrientation
            restWorld[ObjectIdentifier(node)] = simd_normalize(spaceInverse * CharacterRig.worldRotation(node))
        }
        bodyRootRestPosition = root.simdPosition
        if let parent = root.parent {
            // character-space vector → parent-local vector (rotation and scale)
            let parentToSpace = parent.simdConvertTransform(matrix_identity_float4x4, to: space)
            let linear = simd_float3x3(SIMD3<Float>(parentToSpace.columns.0.x, parentToSpace.columns.0.y, parentToSpace.columns.0.z),
                                       SIMD3<Float>(parentToSpace.columns.1.x, parentToSpace.columns.1.y, parentToSpace.columns.1.z),
                                       SIMD3<Float>(parentToSpace.columns.2.x, parentToSpace.columns.2.y, parentToSpace.columns.2.z))
            bodyRootOffsetMatrix = linear.inverse
        } else {
            bodyRootOffsetMatrix = matrix_identity_float3x3
        }

        // Arms: from the rest A / T pose to hanging by the sides.
        for side in 0..<2 {
            let arm = arms[side]
            let restDir = simd_normalize(p(arm.mid) - p(arm.root))
            armRestDirection.append(restDir)
            let sign: Float = side == 0 ? 1 : -1
            let hang = simd_normalize(SIMD3<Float>(0.13 * sign, -1, 0.02))
            armHang.append(simd_quatf(from: restDir, to: hang))
            // Finger curl axes: fingers bend toward the palm (rest palm faces down / inward).
            for finger in fingers[side] {
                let node = finger.node
                guard let child = node.childNodes.first(where: isBone) else { continue }
                let direction = simd_normalize(p(child) - p(node) + SIMD3<Float>(0, 1e-5, 0))
                var palm = SIMD3<Float>(0, -1, 0) - direction * simd_dot(SIMD3<Float>(0, -1, 0), direction)
                if finger.isThumb { palm = SIMD3<Float>(-sign, 0, 0) - direction * simd_dot(SIMD3<Float>(-sign, 0, 0), direction) }
                guard simd_length(palm) > 0.05 else { continue }
                fingerCurlAxis[ObjectIdentifier(node)] = simd_normalize(simd_cross(direction, simd_normalize(palm)))
            }
        }
    }

    private static func worldRotation(_ node: SCNNode) -> simd_quatf {
        let m = node.simdWorldTransform
        var x = SIMD3<Float>(m.columns.0.x, m.columns.0.y, m.columns.0.z)
        var y = SIMD3<Float>(m.columns.1.x, m.columns.1.y, m.columns.1.z)
        x = simd_normalize(x)
        y = simd_normalize(y - x * simd_dot(x, y))
        let z = simd_cross(x, y)
        return simd_quatf(simd_float3x3(x, y, z))
    }

    // MARK: - Animation

    func update(_ input: Input) {
        let dt = min(max(input.deltaTime, 0), 0.1)
        time += dt
        smoothedSpeed += (input.speed - smoothedSpeed) * min(1, dt * 8)
        let v = max(smoothedSpeed, 0)
        airBlend += ((input.grounded ? 0 : 1) - airBlend) * min(1, dt * (input.grounded ? 14 : 6))
        for w in 0..<3 {
            let target: Float = input.weapon.rawValue == w ? 1 : 0
            weaponBlend[w] += (target - weaponBlend[w]) * min(1, dt * 9)
        }
        actionBlend += ((input.action == .none ? 0 : 1) - actionBlend) * min(1, dt * 16)

        // Cadence: step length grows with speed.
        let stepLength = min(max(0.45 + 0.28 * v, 0.5), 2.1)
        let stepsPerSecond = v > 0.05 ? v / stepLength : 0
        phase = (phase + dt * stepsPerSecond * 0.5).truncatingRemainder(dividingBy: 1)

        // Blend weights: idle → walk → jog → sprint.
        let moving = CharacterRig.smooth(0.05, 0.6, v)
        let jog = CharacterRig.smooth(1.8, 3.4, v)
        let sprint = CharacterRig.smooth(3.6, 5.6, v)
        func gait(_ walk: Float, _ jogV: Float, _ sprintV: Float) -> Float {
            let a = walk + (jogV - walk) * jog
            return a + (sprintV - a) * sprint
        }
        let deg = Float.pi / 180
        let thighAmp = gait(24, 32, 44) * deg * moving
        let thighBias = gait(2, 5, 9) * deg * moving
        let kneeSwing = gait(55, 85, 105) * deg * moving
        let kneeStance = gait(5, 16, 20) * deg * moving
        let armSwing = gait(15, 30, 44) * deg * moving
        let elbowBase = gait(14, 72, 88) * deg * moving + 9 * deg * (1 - moving)
        let elbowSwing = gait(6, 14, 18) * deg * moving
        let lean = gait(3, 8, 14) * deg * moving
        let bob = gait(0.022, 0.045, 0.06) * height / 1.7 * moving
        let twist = gait(6, 9, 10) * deg * moving
        let hipRoll = gait(4, 3, 2) * deg * moving

        let tau = 2 * Float.pi
        let breath = sin(time * tau * 0.28)
        let sway = sin(time * tau * 0.13)

        delta.removeAll(keepingCapacity: true)
        let X = SIMD3<Float>(1, 0, 0), Y = SIMD3<Float>(0, 1, 0), Z = SIMD3<Float>(0, 0, 1)
        func rot(_ angle: Float, _ axis: SIMD3<Float>) -> simd_quatf { simd_quatf(angle: angle, axis: axis) }

        // Pelvis twist / roll follow the leading leg; spine counter-twists.
        let s = sin(tau * phase)
        let pelvisTwist = twist * s
        let pelvisRoll = hipRoll * sin(tau * phase * 2) * 0.5 + 0.02 * sway * (1 - moving)
        let pelvisDelta = rot(pelvisTwist, Y) * rot(pelvisRoll, Z)
        delta[ObjectIdentifier(pelvis)] = pelvisDelta

        // Spine: lean forward, counter-twist, breathe; turn toward the look direction.
        let look = max(min(input.lookYaw, 1.2), -1.2)
        let n = Float(max(spine.count, 1))
        var spineDelta = simd_quatf(angle: 0, axis: Y)
        for (k, bone) in spine.enumerated() {
            let f = Float(k + 1) / n
            spineDelta = rot(-pelvisTwist * 1.2 * f + look * 0.35 * f, Y)
                * rot(lean * f + breath * 0.012 * (1 - moving) + airBlend * 0.1 * f, X)
            delta[ObjectIdentifier(bone)] = spineDelta
        }
        // Absolute: the head turns the full look angle and stays level against the lean.
        delta[ObjectIdentifier(head)] = rot(look * 0.9, Y) * rot(lean * 0.35 + breath * 0.01, X)

        // Legs.
        var minDrop = Float.greatestFiniteMagnitude
        for side in 0..<2 {
            let leg = legs[side]
            let p = phase + (side == 0 ? 0 : 0.5)
            let theta = tau * p
            var hip = thighAmp * sin(theta) + thighBias
            // Knee flexion peaks early in swing, just before the thigh passes vertical.
            let swing = max(0, cos(theta + 0.35))
            let stanceBump = pow(max(0, cos(theta - 2.1)), 2)
            var knee = kneeSwing * pow(swing, 1.6) + kneeStance * stanceBump + 4 * deg * (1 - moving)
            // Idle: weight on one leg, the other relaxed.
            if side == 0 { knee += 3 * deg * (1 - moving) * (0.5 + 0.5 * sway) }
            // Air: tuck.
            hip = hip * (1 - airBlend) + airBlend * (side == 0 ? 38 : 14) * deg
            knee = knee * (1 - airBlend) + airBlend * (side == 0 ? 70 : 40) * deg
            if input.sit > 0.001 {
                let s = min(input.sit, 1)
                hip += ((side == 0 ? 86 : 80) * deg - hip) * s
                knee += ((side == 0 ? 96 : 84) * deg - knee) * s
            }
            let shin = hip - knee
            let footFlat = -shin * (1 - 0.6 * swing * moving)
            let thighDelta = pelvisDelta * rot(-hip, X)
            let shinDelta = pelvisDelta * rot(-shin, X)
            let footDelta = pelvisDelta * rot(-(shin + footFlat) - 8 * deg * swing * moving, X)
            delta[ObjectIdentifier(leg.root)] = thighDelta
            delta[ObjectIdentifier(leg.mid)] = shinDelta
            delta[ObjectIdentifier(leg.end)] = footDelta
            if let toe = toes[side] { delta[ObjectIdentifier(toe)] = footDelta }
            let length = leg.upperLength + leg.lowerLength
            minDrop = min(minDrop, length - (leg.upperLength * cos(hip) + leg.lowerLength * cos(shin)))
        }
        let groundDrop = minDrop * (1 - airBlend)
        let bounce = bob * (1 - cos(tau * phase * 2)) * 0.5
        let idleDip = 0.004 * height * (1 - moving) * (0.5 + 0.5 * breath)
        let offset = SIMD3<Float>(0.012 * height * sway * (1 - moving), -groundDrop + bounce - bob * 0.5 - idleDip, 0)
        bodyRoot.simdPosition = bodyRootRestPosition + bodyRootOffsetMatrix * offset

        // Seated: slumped forward a little, head down (just come round).
        if input.sit > 0.001 {
            let s = min(input.sit, 1)
            for bone in spine {
                let base = delta[ObjectIdentifier(bone)] ?? simd_quatf(angle: 0, axis: Y)
                delta[ObjectIdentifier(bone)] = simd_slerp(base, rot(0.11, X) * base, s)
            }
            spineDelta = simd_slerp(spineDelta, rot(Float(spine.count) * 0.11, X) * spineDelta, s)
            let headBase = delta[ObjectIdentifier(head)] ?? simd_quatf(angle: 0, axis: Y)
            delta[ObjectIdentifier(head)] = simd_slerp(headBase, rot(0.32, X) * headBase, s)
        }

        // Arms: hang, swing opposite the legs, flex the elbows; weapon poses blend over.
        for side in 0..<2 {
            let arm = arms[side]
            let p = phase + (side == 0 ? 0.5 : 0)
            let swingAngle = armSwing * sin(tau * p) * (1 - airBlend) + airBlend * 25 * deg
            let elbow = elbowBase + elbowSwing * max(0, sin(tau * p)) + airBlend * 30 * deg
            let sign: Float = side == 0 ? 1 : -1
            let outward = rot(airBlend * 25 * deg * sign, Z)
            var upper = spineDelta * outward * rot(-swingAngle, X) * armHang[side]
            var lower = spineDelta * outward * rot(-swingAngle - elbow, X) * armHang[side]

            // Pistol: both arms forward to eye line, slight bend in the support arm.
            if weaponBlend[1] > 0.001 {
                let target = simd_normalize(SIMD3<Float>(side == 1 ? 0.12 : -0.42, 0.12, 1))
                let aimUpper = spineDelta * simd_quatf(from: armRestDirection[side], to: target)
                let aimLower = spineDelta * rot(side == 1 ? 0 : 0.2, Y) * simd_quatf(from: armRestDirection[side], to: target)
                upper = simd_slerp(upper, aimUpper, weaponBlend[1])
                lower = simd_slerp(lower, aimLower, weaponBlend[1])
            }
            // Knife: right hand low guard in front, left hand raised as a shield.
            if weaponBlend[2] > 0.001 {
                let upperTarget = simd_normalize(side == 1 ? SIMD3<Float>(-0.25, -0.55, 0.8) : SIMD3<Float>(0.35, -0.6, 0.7))
                let lowerTarget = simd_normalize(side == 1 ? SIMD3<Float>(0.05, 0.15, 1) : SIMD3<Float>(-0.3, 0.55, 0.75))
                let knifeUpper = spineDelta * simd_quatf(from: armRestDirection[side], to: upperTarget)
                let knifeLower = spineDelta * simd_quatf(from: armRestDirection[side], to: lowerTarget)
                upper = simd_slerp(upper, knifeUpper, weaponBlend[2])
                lower = simd_slerp(lower, knifeLower, weaponBlend[2])
            }
            // Pistol recoil and aim pitch: the aimed arms tip up together.
            if weaponBlend[1] > 0.001 {
                let tilt = rot(-(input.aimPitch * 0.8 + input.recoil * 0.32) * weaponBlend[1], X)
                upper = tilt * upper
                lower = tilt * rot(-input.recoil * 0.12 * weaponBlend[1], X) * lower
            }
            // One-off actions (punch, slash, carjack pull, slim jim).
            if actionBlend > 0.001, input.action != .none,
               let pose = actionPose(input.action, phase: input.actionPhase, side: side) {
                let actionUpper = spineDelta * simd_quatf(from: armRestDirection[side], to: simd_normalize(pose.0))
                let actionLower = spineDelta * simd_quatf(from: armRestDirection[side], to: simd_normalize(pose.1))
                upper = simd_slerp(upper, actionUpper, actionBlend)
                lower = simd_slerp(lower, actionLower, actionBlend)
            }
            // Seated: forearms resting on the thighs.
            if input.sit > 0.001 {
                let lateral: Float = side == 0 ? 1 : -1
                let sitUpper = spineDelta * simd_quatf(from: armRestDirection[side],
                                                       to: simd_normalize(SIMD3<Float>(0.12 * lateral, -0.8, 0.5)))
                let sitLower = spineDelta * simd_quatf(from: armRestDirection[side],
                                                       to: simd_normalize(SIMD3<Float>(-0.08 * lateral, -0.42, 1)))
                upper = simd_slerp(upper, sitUpper, min(input.sit, 1))
                lower = simd_slerp(lower, sitLower, min(input.sit, 1))
            }
            if let clavicle = clavicles[side] { delta[ObjectIdentifier(clavicle)] = spineDelta }
            delta[ObjectIdentifier(arm.root)] = upper
            delta[ObjectIdentifier(arm.mid)] = lower
            delta[ObjectIdentifier(arm.end)] = lower

            // Relaxed hand; tighter grip when holding something.
            let grip = side == 1 ? max(weaponBlend[1], weaponBlend[2]) : weaponBlend[1] * 0.6
            for finger in fingers[side] {
                guard let axis = fingerCurlAxis[ObjectIdentifier(finger.node)] else {
                    delta[ObjectIdentifier(finger.node)] = lower
                    continue
                }
                let base: Float = finger.isThumb ? 12 : (finger.depth == 0 ? 18 : 24)
                let curl = (base + grip * (finger.isThumb ? 15 : 38)) * deg
                // Cumulative down the finger: rest-frame curl about the finger's own axis.
                let cumulative = curl * Float(finger.depth + 1)
                delta[ObjectIdentifier(finger.node)] = lower * rot(cumulative, axis)
            }
        }

        apply()
    }

    /// Upper / lower arm directions (body space: +Z forward, +X the character's
    /// left, side 0 = left) for an action at `phase`, or nil to leave that arm alone.
    private func actionPose(_ action: Action, phase t: Float, side: Int) -> (SIMD3<Float>, SIMD3<Float>)? {
        let lateral: Float = side == 0 ? 1 : -1        // outward for this arm
        switch action {
        case .none:
            return nil
        case .punch:
            if side == 0 {
                // Guard: left fist up by the chin.
                return (SIMD3<Float>(0.3, -0.75, 0.55), SIMD3<Float>(-0.35, 0.75, 0.55))
            }
            // Wind back, snap out, recover.
            let out = sin(min(max((t - 0.15) / 0.55, 0), 1) * Float.pi)
            let upper = simd_mix(SIMD3<Float>(-0.25, -0.7, 0.3), SIMD3<Float>(0.12, 0.05, 1), SIMD3<Float>(repeating: out))
            let lower = simd_mix(SIMD3<Float>(0.1, 0.7, 0.7), SIMD3<Float>(0.1, 0.06, 1), SIMD3<Float>(repeating: out))
            return (upper, lower)
        case .slash:
            if side == 0 { return (SIMD3<Float>(0.45, -0.6, 0.65), SIMD3<Float>(-0.2, 0.4, 0.9)) }
            // High on the right, across the body to low left.
            let s = min(max((t - 0.1) / 0.6, 0), 1)
            let k = s * s * (3 - 2 * s)
            let upper = simd_mix(SIMD3<Float>(-0.7, 0.55, 0.3), SIMD3<Float>(0.55, -0.35, 0.75), SIMD3<Float>(repeating: k))
            let lower = simd_mix(SIMD3<Float>(-0.55, 0.75, 0.4), SIMD3<Float>(0.75, -0.2, 0.65), SIMD3<Float>(repeating: k))
            return (upper, lower)
        case .pull:
            // Reach for the handle (both hands), then haul back and out.
            let reach = min(t / 0.35, 1)
            let haul = min(max((t - 0.35) / 0.4, 0), 1)
            let forward = SIMD3<Float>(0.15 * lateral * -1, -0.35, 1)
            let back = SIMD3<Float>(0.35 * lateral, -0.75, 0.25)
            let upper = simd_mix(simd_mix(SIMD3<Float>(0.15 * lateral, -1, 0.1), forward, SIMD3<Float>(repeating: reach)),
                                 back, SIMD3<Float>(repeating: haul))
            let lower = simd_mix(forward + SIMD3<Float>(0, 0.25, 0), SIMD3<Float>(-0.1 * lateral, -0.2, 1),
                                 SIMD3<Float>(repeating: haul))
            return (upper, lower)
        case .limp:
            let flail = sin(t * 9 + Float(side) * 1.7) * 0.35
            let upper = SIMD3<Float>(0.85 * lateral, 0.25 + flail, -0.15 + flail * 0.5)
            let lower = SIMD3<Float>(0.6 * lateral, 0.55 - flail, 0.35)
            return (upper, lower)
        case .getUp:
            return (SIMD3<Float>(0.3 * lateral, -0.6, 0.75), SIMD3<Float>(0.08 * lateral, -0.95, 0.35))
        case .handsUp:
            return (SIMD3<Float>(0.55 * lateral, 0.8, 0.12), SIMD3<Float>(0.12 * lateral, 1, 0.05))
        case .slimJim:
            if side == 0 {
                // Left hand braced high on the door frame.
                return (SIMD3<Float>(0.2, 0.35, 0.95), SIMD3<Float>(-0.15, 0.55, 0.8))
            }
            // Right hand works the strip down the window seal, jiggling.
            let jiggle = sin(t * 2 * Float.pi * 7) * 0.22
            let upper = SIMD3<Float>(-0.12, -0.5, 0.85)
            let lower = SIMD3<Float>(0.05, -0.25 + jiggle, 1)
            return (upper, lower)
        }
    }

    /// Jumps straight to a steady state (no smoothing) at a given gait phase.
    /// For previews and tests.
    func settle(_ input: Input, phase newPhase: Float) {
        smoothedSpeed = input.speed
        airBlend = input.grounded ? 0 : 1
        for w in 0..<3 { weaponBlend[w] = input.weapon.rawValue == w ? 1 : 0 }
        phase = newPhase
        var still = input
        still.deltaTime = 0
        still.speed = input.speed
        update(still)
    }

    /// Writes local orientations top-down: local = parentWorld⁻¹ · (Δ · restWorld).
    private func apply() {
        let spaceRotation = CharacterRig.worldRotation(space)
        currentWorld.removeAll(keepingCapacity: true)
        for node in driven {
            let id = ObjectIdentifier(node)
            guard let rest = restWorld[id], let local = restLocal[id] else { continue }
            let parentWorld: simd_quatf
            if let parent = node.parent, let cached = currentWorld[ObjectIdentifier(parent)] {
                parentWorld = cached
            } else if let parent = node.parent {
                parentWorld = simd_normalize(simd_inverse(spaceRotation) * CharacterRig.worldRotation(parent))
            } else {
                parentWorld = simd_quatf(angle: 0, axis: SIMD3<Float>(0, 1, 0))
            }
            if let d = delta[id] {
                let desired = simd_normalize(d * rest)
                node.simdOrientation = simd_normalize(simd_inverse(parentWorld) * desired)
                currentWorld[id] = desired
            } else {
                node.simdOrientation = local
                currentWorld[id] = simd_normalize(parentWorld * local)
            }
        }
    }

    /// Character-space position of a joint (after the last `update`).
    func position(of node: SCNNode) -> SIMD3<Float> {
        node.simdConvertPosition(.zero, to: space)
    }

    static func smooth(_ a: Float, _ b: Float, _ x: Float) -> Float {
        let t = min(max((x - a) / (b - a), 0), 1)
        return t * t * (3 - 2 * t)
    }
}

// MARK: - Skinned bounds

/// Bounds of skinned meshes as actually drawn (vertices run through the
/// skinner at the current joint transforms). Node bounding boxes of skinned
/// geometry are in the mesh's bind space, which can be a different unit
/// entirely (Lucia's meshes are ~9 units tall, her skeleton ~163).
enum SkinnedBounds {
    static func of(_ root: SCNNode, in space: SCNNode, stride sampleStride: Int = 7) -> (min: SIMD3<Float>, max: SIMD3<Float>)? {
        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var hi = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        var any = false
        let spaceInverse = simd_inverse(space.simdWorldTransform)
        root.enumerateHierarchy { node, _ in
            guard let geometry = node.geometry, let vertexSource = geometry.sources(for: .vertex).first,
                  let positions = readVector(vertexSource) else { return }
            let count = vertexSource.vectorCount
            if let skinner = node.skinner, let weights = readVector(skinner.boneWeights),
               let indices = readVector(skinner.boneIndices) {
                let weightsSource = skinner.boneWeights
                let k = weightsSource.componentsPerVector
                let inverseBinds = (skinner.boneInverseBindTransforms ?? []).map { $0.scnMatrix4Value }
                let boneWorld = skinner.bones.map { $0.simdWorldTransform }
                let bind = simd_float4x4(skinner.baseGeometryBindTransform)
                for v in Swift.stride(from: 0, to: count, by: sampleStride) {
                    let local = bind * SIMD4<Float>(positions[v * 3], positions[v * 3 + 1], positions[v * 3 + 2], 1)
                    var world = SIMD4<Float>(0, 0, 0, 0)
                    var total: Float = 0
                    for j in 0..<k {
                        let w = weights[v * k + j]
                        let b = Int(indices[v * k + j])
                        guard w > 0, b >= 0, b < boneWorld.count, b < inverseBinds.count else { continue }
                        world += w * (boneWorld[b] * simd_float4x4(inverseBinds[b]) * local)
                        total += w
                    }
                    guard total > 0.001 else { continue }
                    let s = spaceInverse * (world / total)
                    lo = simd_min(lo, SIMD3<Float>(s.x, s.y, s.z))
                    hi = simd_max(hi, SIMD3<Float>(s.x, s.y, s.z))
                    any = true
                }
            } else {
                let toSpace = spaceInverse * node.simdWorldTransform
                for v in Swift.stride(from: 0, to: count, by: sampleStride) {
                    let s = toSpace * SIMD4<Float>(positions[v * 3], positions[v * 3 + 1], positions[v * 3 + 2], 1)
                    lo = simd_min(lo, SIMD3<Float>(s.x, s.y, s.z))
                    hi = simd_max(hi, SIMD3<Float>(s.x, s.y, s.z))
                    any = true
                }
            }
        }
        return any ? (lo, hi) : nil
    }

    /// Reads any float / integer vertex source into Floats (components packed).
    static func readVector(_ source: SCNGeometrySource) -> [Float]? {
        let count = source.vectorCount, components = source.componentsPerVector
        let bytes = source.bytesPerComponent, stride = source.dataStride, offset = source.dataOffset
        guard count > 0, components > 0 else { return nil }
        var out = [Float](repeating: 0, count: count * components)
        source.data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            for v in 0..<count {
                for c in 0..<components {
                    let at = offset + v * stride + c * bytes
                    guard at + bytes <= raw.count else { continue }
                    let ptr = base + at
                    let value: Float
                    if source.usesFloatComponents {
                        value = bytes == 8 ? Float(ptr.loadUnaligned(as: Double.self)) : ptr.loadUnaligned(as: Float.self)
                    } else {
                        switch bytes {
                        case 1: value = Float(ptr.load(as: UInt8.self))
                        case 2: value = Float(ptr.loadUnaligned(as: UInt16.self))
                        default: value = Float(ptr.loadUnaligned(as: UInt32.self))
                        }
                    }
                    out[v * components + c] = value
                }
            }
        }
        return out
    }
}
