import Foundation
import ImageIO
import SceneKit
import simd

/// A pedestrian prepared offline by `tools/pedprep` (`.gdaped`): one decimated
/// mesh in one texture atlas, auto-rigged onto a fixed 16-joint skeleton.
///
/// The skeleton is the same for every model, so the walk cycle in
/// `PedInstance.pose` needs no per-model discovery: joints sit at their rest
/// positions with identity orientation, and the arms carry a rest correction
/// (`armDown`) that brings T- / A-posed arms down to the sides.
///
/// Portable (SceneKit + ImageIO only): `tools/pedprep` compiles this file to
/// render its previews with exactly the code the game runs.
final class PedModel {
    enum Joint: Int, CaseIterable {
        case root, spine, chest, neck
        case shoulderL, elbowL, wristL, shoulderR, elbowR, wristR
        case hipL, kneeL, ankleL, hipR, kneeR, ankleR
    }

    static let parents: [Int] = [-1, 0, 1, 2, 2, 4, 5, 2, 7, 8, 0, 10, 11, 0, 13, 14]
    static let jointNames = ["root", "spine", "chest", "neck", "shoulder.L", "elbow.L", "wrist.L",
                             "shoulder.R", "elbow.R", "wrist.R", "hip.L", "knee.L", "ankle.L",
                             "hip.R", "knee.R", "ankle.R"]
    static let magic: UInt32 = 0x5041_4447 // "GDAP"
    static let version: UInt32 = 1
    static let vertexStride = 40

    let name: String
    let height: Float
    /// Rest position of each joint in model space (feet at y = 0, facing +Z, left = +X).
    let rest: [SIMD3<Float>]
    let geometry: SCNGeometry
    let boneWeights: SCNGeometrySource
    let boneIndices: SCNGeometrySource
    let triangleCount: Int
    /// Per side (L, R): rotation taking the modelled arm to hanging at the side.
    let armDown: [simd_quatf]
    /// Per side: elbow flexion axis in the shoulder joint's frame.
    let elbowAxis: [SIMD3<Float>]

    /// Loads `<name>.gdaped` with its atlas (`<name>.jpg` / `.png` next to it unless given).
    static func load(url: URL, atlas: Any? = nil, roughness: CGFloat = 0.62) -> PedModel? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        let name = url.deletingPathExtension().lastPathComponent
        var texture = atlas
        if texture == nil {
            for ext in ["jpg", "png"] {
                let candidate = url.deletingPathExtension().appendingPathExtension(ext)
                if let source = CGImageSourceCreateWithURL(candidate as CFURL, nil),
                   let image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                    texture = image
                    break
                }
            }
        }
        return PedModel(name: name, data: data, atlas: texture, roughness: roughness)
    }

    init?(name: String, data: Data, atlas: Any?, roughness: CGFloat) {
        func u32(_ at: Int) -> UInt32 { data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: at, as: UInt32.self) } }
        func i32(_ at: Int) -> Int32 { data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: at, as: Int32.self) } }
        func f32(_ at: Int) -> Float { data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: at, as: Float.self) } }
        guard data.count >= 24, u32(0) == PedModel.magic, u32(4) == PedModel.version else { return nil }
        let vertexCount = Int(u32(8)), indexCount = Int(u32(12)), jointCount = Int(u32(16))
        guard jointCount == Joint.allCases.count, vertexCount > 0, vertexCount <= 65535, indexCount % 3 == 0 else { return nil }
        let jointsAt = 24
        let verticesAt = jointsAt + jointCount * 16
        let indicesAt = verticesAt + vertexCount * PedModel.vertexStride
        guard data.count >= indicesAt + indexCount * 2 else { return nil }

        self.name = name
        height = f32(20)
        var rest: [SIMD3<Float>] = []
        for j in 0..<jointCount {
            let at = jointsAt + j * 16
            guard Int(i32(at)) == PedModel.parents[j] else { return nil }
            rest.append(SIMD3<Float>(f32(at + 4), f32(at + 8), f32(at + 12)))
        }
        self.rest = rest

        var weights = [Float](repeating: 0, count: vertexCount * 4)
        var indices = [UInt16](repeating: 0, count: vertexCount * 4)
        data.withUnsafeBytes { raw in
            for v in 0..<vertexCount {
                let at = verticesAt + v * PedModel.vertexStride + 32
                var total: Float = 0
                for k in 0..<4 {
                    indices[v * 4 + k] = UInt16(min(raw[at + k], UInt8(jointCount - 1)))
                    let w = Float(raw[at + 4 + k]) / 255
                    weights[v * 4 + k] = w
                    total += w
                }
                if total > 0 {
                    for k in 0..<4 { weights[v * 4 + k] /= total }
                } else {
                    weights[v * 4] = 1
                }
            }
        }
        let vertexData = data.subdata(in: verticesAt..<indicesAt)
        let stride = PedModel.vertexStride
        let positions = SCNGeometrySource(data: vertexData, semantic: .vertex, vectorCount: vertexCount,
                                          usesFloatComponents: true, componentsPerVector: 3, bytesPerComponent: 4,
                                          dataOffset: 0, dataStride: stride)
        let normals = SCNGeometrySource(data: vertexData, semantic: .normal, vectorCount: vertexCount,
                                        usesFloatComponents: true, componentsPerVector: 3, bytesPerComponent: 4,
                                        dataOffset: 12, dataStride: stride)
        let uvs = SCNGeometrySource(data: vertexData, semantic: .texcoord, vectorCount: vertexCount,
                                    usesFloatComponents: true, componentsPerVector: 2, bytesPerComponent: 4,
                                    dataOffset: 24, dataStride: stride)
        let element = SCNGeometryElement(data: data.subdata(in: indicesAt..<(indicesAt + indexCount * 2)),
                                         primitiveType: .triangles, primitiveCount: indexCount / 3, bytesPerIndex: 2)
        let geometry = SCNGeometry(sources: [positions, normals, uvs], elements: [element])
        geometry.name = "ped.\(name)"

        let material = SCNMaterial()
        material.name = "ped.\(name)"
        material.lightingModel = .physicallyBased
        material.diffuse.contents = atlas ?? CGColor(gray: 0.6, alpha: 1)
        material.diffuse.mipFilter = .linear
        material.diffuse.wrapS = .clamp
        material.diffuse.wrapT = .clamp
        material.metalness.contents = 0.0
        // Skin and cloth: a soft sheen that picks up the environment (no flat "matte clay" look).
        material.roughness.contents = roughness
        material.isDoubleSided = false
        geometry.materials = [material]
        self.geometry = geometry
        triangleCount = indexCount / 3

        boneWeights = SCNGeometrySource(data: weights.withUnsafeBufferPointer { Data(buffer: $0) },
                                        semantic: .boneWeights, vectorCount: vertexCount, usesFloatComponents: true,
                                        componentsPerVector: 4, bytesPerComponent: 4, dataOffset: 0, dataStride: 16)
        boneIndices = SCNGeometrySource(data: indices.withUnsafeBufferPointer { Data(buffer: $0) },
                                        semantic: .boneIndices, vectorCount: vertexCount, usesFloatComponents: false,
                                        componentsPerVector: 4, bytesPerComponent: 2, dataOffset: 0, dataStride: 8)

        // Arm rest correction: whatever the modelled pose (T, A, hanging), the
        // walk cycle starts from arms hanging slightly away from the body.
        var down: [simd_quatf] = []
        var axes: [SIMD3<Float>] = []
        for (shoulder, wrist, side) in [(Joint.shoulderL, Joint.wristL, Float(1)), (.shoulderR, .wristR, -1)] {
            let modelled = simd_normalize(rest[wrist.rawValue] - rest[shoulder.rawValue])
            let hanging = simd_normalize(SIMD3<Float>(0.13 * side, -1, 0.03))
            let q = simd_quatf(from: modelled, to: hanging)
            down.append(q)
            axes.append(simd_normalize(q.inverse.act(SIMD3<Float>(1, 0, 0))))
        }
        armDown = down
        elbowAxis = axes
    }

    func makeInstance() -> PedInstance { PedInstance(model: self) }
}

/// One posable copy of a `PedModel` (shares the mesh, texture and weights).
final class PedInstance {
    let model: PedModel
    /// Container: the skinned mesh and the skeleton root are siblings in it.
    let node = SCNNode()
    let mesh: SCNNode
    let joints: [SCNNode]
    /// Holding a phone to the right ear (calling the police).
    var phone = false

    /// Whole-body reactions laid over the walk cycle.
    enum Gesture: UInt8 {
        case none
        /// Gun pointed at them: arms raised high, a slight tremble.
        case handsUp
        /// Crouched, arms over the head.
        case cower
        /// Stabbed: hunched, right hand clutching the side.
        case holdSide
        /// Fists up (fighting back); `punch` extends the right arm.
        case guardUp
        /// Pistol in both hands at eye level (officers).
        case aimGun
        /// Crouched behind cover, pistol held at the chest.
        case crouchAim
    }
    var gesture = Gesture.none
    /// 0 … 1: right jab extension (guard only).
    var punch: Float = 0
    /// 0 … 1: hit reaction, snapping the upper body back.
    var stagger: Float = 0

    init(model: PedModel) {
        self.model = model
        node.name = "ped.\(model.name)"
        var joints: [SCNNode] = []
        for (j, parent) in PedModel.parents.enumerated() {
            let joint = SCNNode()
            joint.name = PedModel.jointNames[j]
            let offset = parent < 0 ? model.rest[j] : model.rest[j] - model.rest[parent]
            joint.simdPosition = offset
            (parent < 0 ? node : joints[parent]).addChildNode(joint)
            joints.append(joint)
        }
        self.joints = joints

        // geometry.copy() shares the vertex buffers; the skinner is per instance.
        let geometry = (model.geometry.copy() as? SCNGeometry) ?? model.geometry
        let inverseBinds = model.rest.map { position -> NSValue in
            var m = matrix_identity_float4x4
            m.columns.3 = SIMD4<Float>(-position.x, -position.y, -position.z, 1)
            return NSValue(scnMatrix4: SCNMatrix4(m))
        }
        let skinner = SCNSkinner(baseGeometry: geometry, bones: joints, boneInverseBindTransforms: inverseBinds,
                                 boneWeights: model.boneWeights, boneIndices: model.boneIndices)
        skinner.skeleton = joints[0]
        mesh = SCNNode(geometry: geometry)
        mesh.name = "ped.mesh"
        mesh.skinner = skinner
        mesh.castsShadow = true
        node.insertChildNode(mesh, at: 0)
        pose(phase: 0, amount: 0, time: 0)
    }

    /// Procedural walk cycle. `phase` advances 2π per two steps; `amount` is the
    /// stride (0 standing, 1 walking, ~1.6 running); `time` drives idle breathing.
    func pose(phase: Float, amount: Float, time: Float) {
        let a = max(amount, 0)
        let s = sin(phase), c = cos(phase)
        let x = SIMD3<Float>(1, 0, 0), y = SIMD3<Float>(0, 1, 0), z = SIMD3<Float>(0, 0, 1)
        func q(_ angle: Float, _ axis: SIMD3<Float>) -> simd_quatf { simd_quatf(angle: angle, axis: axis) }

        // Legs: positive swing = forward (rotation about -X takes -Y toward +Z).
        let thigh: Float = 0.42 * min(a, 1.3)
        let swingL = thigh * s, swingR = -thigh * s
        let kneeL = 0.06 + (0.08 + 0.85 * pow(max(0, c), 2)) * min(a, 1.4)
        let kneeR = 0.06 + (0.08 + 0.85 * pow(max(0, -c), 2)) * min(a, 1.4)
        set(.hipL, q(-swingL, x))
        set(.hipR, q(-swingR, x))
        set(.kneeL, q(kneeL, x))
        set(.kneeR, q(kneeR, x))
        set(.ankleL, q(0.7 * (swingL - kneeL) + 0.04, x))
        set(.ankleR, q(0.7 * (swingR - kneeR) + 0.04, x))

        // Arms swing against the legs; elbows bend more on the forward swing.
        let armSwing: Float = 0.34 * min(a, 1.5)
        let armL = -armSwing * s, armR = armSwing * s
        let breathe = 0.012 * sin(time * 1.7)
        set(.shoulderL, q(-armL, x) * model.armDown[0])
        set(.shoulderR, q(-armR, x) * model.armDown[1])
        set(.elbowL, q(-(0.22 + 0.5 * max(0, armL) + 0.1 * a), model.elbowAxis[0]))
        set(.elbowR, q(-(0.22 + 0.5 * max(0, armR) + 0.1 * a), model.elbowAxis[1]))
        if phone {
            // Upper arm forward and out, forearm folded up: the hand at the ear.
            set(.shoulderR, q(-0.55, x) * q(-0.35, z) * model.armDown[1])
            set(.elbowR, q(-2.35, model.elbowAxis[1]))
        }

        // Torso: pelvis turns with the forward leg, chest counter-rotates, head stays level.
        let twist = 0.08 * min(a, 1.3) * s
        set(.root, q(twist, y) * q(0.035 * min(a, 1.3) * c, z) * q(0.04 * max(a - 1, 0), x))
        set(.spine, q(-0.4 * twist, y) * q(0.03 * min(a, 1.5) + breathe, x))
        set(.chest, q(-1.1 * twist, y) * q(breathe, x))
        set(.neck, q(0.5 * twist, y) * q(-0.03 * min(a, 1.5), x))
        applyGesture(time: time, moving: a > 0.05)
    }

    /// Rotations about X: negative raises a limb forward (it hangs along −Y,
    /// the body faces +Z) and positive bends the spine forward; about Z the
    /// left arm (+X side) swings out with positive angles, the right with negative.
    private func applyGesture(time: Float, moving: Bool) {
        let x = SIMD3<Float>(1, 0, 0), y = SIMD3<Float>(0, 1, 0), z = SIMD3<Float>(0, 0, 1)
        func q(_ angle: Float, _ axis: SIMD3<Float>) -> simd_quatf { simd_quatf(angle: angle, axis: axis) }
        var drop: Float = 0
        switch gesture {
        case .none:
            break
        case .handsUp:
            let tremble = 0.025 * sin(time * 21)
            set(.shoulderL, q(-2.5 + tremble, x) * q(0.34, z) * model.armDown[0])
            set(.shoulderR, q(-2.5 - tremble, x) * q(-0.34, z) * model.armDown[1])
            set(.elbowL, q(-0.6, model.elbowAxis[0]))
            set(.elbowR, q(-0.6, model.elbowAxis[1]))
            set(.chest, q(-0.07, x))
            set(.neck, q(0.06 + tremble, x))
        case .cower:
            drop = 0.38
            set(.hipL, q(-1.25, x) * q(0.14, z))
            set(.hipR, q(-1.25, x) * q(-0.14, z))
            set(.kneeL, q(2.0, x))
            set(.kneeR, q(2.0, x))
            set(.ankleL, q(-0.75, x))
            set(.ankleR, q(-0.75, x))
            set(.spine, q(0.42, x))
            set(.chest, q(0.3, x))
            set(.neck, q(0.35, x))
            // Forearms crossed over the head.
            set(.shoulderL, q(-2.3, x) * q(-0.3, z) * model.armDown[0])
            set(.shoulderR, q(-2.3, x) * q(0.3, z) * model.armDown[1])
            set(.elbowL, q(-2.1, model.elbowAxis[0]))
            set(.elbowR, q(-2.1, model.elbowAxis[1]))
        case .holdSide:
            let sway = moving ? 0.05 * sin(time * 6) : 0
            set(.spine, q(0.3, x) * q(-0.12 + sway, z))
            set(.chest, q(0.16, x))
            set(.neck, q(-0.12, x))
            // Right hand pressed to the right side of the belly; left arm out for balance.
            set(.shoulderR, q(-0.4, x) * q(0.3, z) * model.armDown[1])
            set(.elbowR, q(-1.8, model.elbowAxis[1]))
            set(.shoulderL, q(-0.25, x) * q(0.28, z) * model.armDown[0])
            set(.elbowL, q(-0.55, model.elbowAxis[0]))
        case .guardUp:
            if !moving {
                drop = 0.05
                set(.hipL, q(-0.18, x))
                set(.hipR, q(-0.12, x))
                set(.kneeL, q(0.32, x))
                set(.kneeR, q(0.26, x))
                set(.ankleL, q(-0.14, x))
                set(.ankleR, q(-0.14, x))
            }
            let p = min(max(punch, 0), 1)
            let bounce = 0.04 * sin(time * 7)
            set(.shoulderL, q(-1.3 + bounce, x) * q(-0.22, z) * model.armDown[0])
            set(.elbowL, q(-2.05, model.elbowAxis[0]))
            set(.shoulderR, q(-1.25 - 0.3 * p - bounce, x) * q(0.22 * (1 - p), z) * model.armDown[1])
            set(.elbowR, q(-2.05 + 1.85 * p, model.elbowAxis[1]))
            set(.spine, q(0.12, x))
            set(.chest, q(0.06, x) * q(-0.38 * p, y))
            set(.neck, q(-0.05, x) * q(0.3 * p, y))
        case .aimGun:
            // Weaver-ish stance: right arm straight out, left hand cupping it.
            set(.shoulderR, q(-1.5, x) * q(0.12, z) * model.armDown[1])
            set(.elbowR, q(-0.12, model.elbowAxis[1]))
            set(.shoulderL, q(-1.4, x) * q(-0.45, z) * model.armDown[0])
            set(.elbowL, q(-0.65, model.elbowAxis[0]))
            set(.chest, q(0.03, x) * q(0.12, y))
            set(.neck, q(-0.04, x) * q(-0.1, y))
        case .crouchAim:
            drop = 0.3
            set(.hipL, q(-1.0, x) * q(0.1, z))
            set(.hipR, q(-0.55, x) * q(-0.1, z))
            set(.kneeL, q(1.7, x))
            set(.kneeR, q(1.35, x))
            set(.ankleL, q(-0.7, x))
            set(.ankleR, q(-0.8, x))
            set(.spine, q(0.3, x))
            set(.chest, q(0.1, x))
            set(.neck, q(-0.25, x))
            set(.shoulderR, q(-0.95, x) * q(0.3, z) * model.armDown[1])
            set(.elbowR, q(-1.3, model.elbowAxis[1]))
            set(.shoulderL, q(-0.9, x) * q(-0.35, z) * model.armDown[0])
            set(.elbowL, q(-1.45, model.elbowAxis[0]))
        }
        if stagger > 0.001 {
            let s = min(stagger, 1)
            set(.spine, q(-0.32 * s, x) * joints[PedModel.Joint.spine.rawValue].simdOrientation)
            set(.chest, q(-0.18 * s, x) * joints[PedModel.Joint.chest.rawValue].simdOrientation)
            set(.neck, q(-0.3 * s, x) * joints[PedModel.Joint.neck.rawValue].simdOrientation)
        }
        joints[0].simdPosition = model.rest[0] - SIMD3<Float>(0, drop, 0)
    }

    private func set(_ joint: PedModel.Joint, _ rotation: simd_quatf) {
        joints[joint.rawValue].simdOrientation = rotation
    }
}
