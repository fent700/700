import Foundation
import SceneKit
import UIKit
import simd

/// The VCPD air unit (four stars and up): a small procedural helicopter that
/// flies in from the edge of the city, circles the player at ~38 m while it
/// can see them, or sweeps the search zone, with a searchlight (a soft cone
/// and a bright pool on the ground, strongest at night).
final class PoliceHelicopter {
    let node = SCNNode()
    private let rotor = SCNNode()
    private let tailRotor = SCNNode()
    private let beam = SCNNode()
    private let pool = SCNNode()
    private let beamMaterial = SCNMaterial()
    private let poolMaterial = SCNMaterial()

    private(set) var isActive = false
    private var velocity = SIMD3<Float>(repeating: 0)
    private var orbit: Float = 0
    private var sweep: Float = 0
    private var losAge: Float = 0
    private var sees = false
    private var lightPoint = SIMD3<Float>(repeating: 0)
    private var leaving = false
    private let altitude: Float = 32
    /// Where the camera is (set each frame): the beam hides when the camera is
    /// in or right next to it, since an additive cone filling the screen washes
    /// the picture out (worst at night, when exposure is high).
    var cameraPosition = SIMD3<Float>(repeating: 0)
    private var strobe: Float = 0
    private var navLights: [SCNNode] = []

    var position: SIMD3<Float> { node.simdWorldPosition }
    var forward: SIMD3<Float> {
        let f = node.simdWorldFront * -1
        let flat = SIMD3<Float>(f.x, 0, f.z)
        return simd_length(flat) > 0.01 ? simd_normalize(flat) : SIMD3<Float>(0, 0, 1)
    }

    init(scene: SCNScene) {
        node.name = "PoliceHelicopter"
        func pbr(_ color: UIColor, metal: CGFloat = 0.3, rough: CGFloat = 0.4) -> SCNMaterial {
            let m = SCNMaterial()
            m.lightingModel = .physicallyBased
            m.diffuse.contents = color
            m.metalness.contents = metal
            m.roughness.contents = rough
            return m
        }
        let white = pbr(UIColor(white: 0.92, alpha: 1))
        let navy = pbr(UIColor(red: 0.05, green: 0.1, blue: 0.28, alpha: 1))
        let glass = pbr(UIColor(red: 0.05, green: 0.08, blue: 0.1, alpha: 1), metal: 0.8, rough: 0.08)
        let dark = pbr(UIColor(white: 0.12, alpha: 1), metal: 0.6, rough: 0.5)

        let body = SCNNode(geometry: SCNCapsule(capRadius: 1.0, height: 4.4))
        body.geometry?.firstMaterial = white
        body.simdOrientation = simd_quatf(angle: Float.pi / 2, axis: SIMD3<Float>(1, 0, 0))
        let stripe = SCNNode(geometry: SCNCapsule(capRadius: 1.02, height: 2.6))
        stripe.geometry?.firstMaterial = navy
        stripe.simdScale = SIMD3<Float>(1, 1, 0.45)
        stripe.simdPosition = SIMD3<Float>(0, 0, -0.35)
        body.addChildNode(stripe)
        let canopy = SCNNode(geometry: SCNSphere(radius: 0.95))
        canopy.geometry?.firstMaterial = glass
        canopy.simdScale = SIMD3<Float>(0.95, 0.75, 1)
        canopy.simdPosition = SIMD3<Float>(0, 0.15, 1.55)
        let boom = SCNNode(geometry: SCNCylinder(radius: 0.22, height: 4.2))
        boom.geometry?.firstMaterial = white
        boom.simdOrientation = simd_quatf(angle: Float.pi / 2, axis: SIMD3<Float>(1, 0, 0))
        boom.simdPosition = SIMD3<Float>(0, 0.35, -3.7)
        let fin = SCNNode(geometry: SCNBox(width: 0.08, height: 1.3, length: 0.7, chamferRadius: 0.04))
        fin.geometry?.firstMaterial = navy
        fin.simdPosition = SIMD3<Float>(0, 0.85, -5.6)
        tailRotor.geometry = SCNBox(width: 0.04, height: 1.2, length: 0.12, chamferRadius: 0.02)
        tailRotor.geometry?.firstMaterial = dark
        tailRotor.simdPosition = SIMD3<Float>(0.12, 0.85, -5.7)
        for x: Float in [-0.75, 0.75] {
            let skid = SCNNode(geometry: SCNCylinder(radius: 0.06, height: 3.4))
            skid.geometry?.firstMaterial = dark
            skid.simdOrientation = simd_quatf(angle: Float.pi / 2, axis: SIMD3<Float>(1, 0, 0))
            skid.simdPosition = SIMD3<Float>(x, -1.25, 0.2)
            node.addChildNode(skid)
        }
        let mast = SCNNode(geometry: SCNCylinder(radius: 0.12, height: 0.5))
        mast.geometry?.firstMaterial = dark
        mast.simdPosition = SIMD3<Float>(0, 1.15, 0.2)
        // Main rotor: two long blades plus a faint disc for the blur.
        let blade = SCNBox(width: 10.5, height: 0.04, length: 0.32, chamferRadius: 0.02)
        blade.firstMaterial = dark
        for angle: Float in [0, Float.pi / 2] {
            let b = SCNNode(geometry: blade)
            b.simdOrientation = simd_quatf(angle: angle, axis: SIMD3<Float>(0, 1, 0))
            rotor.addChildNode(b)
        }
        let blur = SCNNode(geometry: SCNCylinder(radius: 5.2, height: 0.01))
        let blurMaterial = SCNMaterial()
        blurMaterial.lightingModel = .constant
        blurMaterial.diffuse.contents = UIColor(white: 0.1, alpha: 0.18)
        blurMaterial.writesToDepthBuffer = false
        blur.geometry?.firstMaterial = blurMaterial
        blur.castsShadow = false
        rotor.addChildNode(blur)
        rotor.simdPosition = SIMD3<Float>(0, 1.4, 0.2)

        // Searchlight: an additive cone from the nose down to the pool on the ground.
        beamMaterial.lightingModel = .constant
        beamMaterial.diffuse.contents = UIColor(red: 1, green: 0.97, blue: 0.85, alpha: 1)
        // Additive blending adds the colour as is (transparency doesn't scale it),
        // so the brightness lives in the colour's intensity: a full-strength cone
        // was a solid white wedge on screen, worse at night with exposure raised.
        beamMaterial.blendMode = .add
        beamMaterial.writesToDepthBuffer = false
        beamMaterial.isDoubleSided = true
        beamMaterial.diffuse.intensity = 0.04
        let cone = SCNCone(topRadius: 0.15, bottomRadius: 4.5, height: 1)
        cone.radialSegmentCount = 24
        cone.firstMaterial = beamMaterial
        beam.geometry = cone
        beam.castsShadow = false
        poolMaterial.lightingModel = .constant
        poolMaterial.diffuse.contents = ProceduralTextures.radialGlow(size: 128)
        poolMaterial.blendMode = .add
        poolMaterial.diffuse.intensity = 0.25
        poolMaterial.writesToDepthBuffer = false
        poolMaterial.readsFromDepthBuffer = true
        let disc = SCNPlane(width: 11, height: 11)
        disc.firstMaterial = poolMaterial
        pool.geometry = disc
        pool.simdOrientation = simd_quatf(angle: -Float.pi / 2, axis: SIMD3<Float>(1, 0, 0))
        pool.castsShadow = false
        pool.renderingOrder = 5

        for part in [body, canopy, boom, fin, tailRotor, mast, rotor] { node.addChildNode(part) }
        // Navigation lights (emissive only): red port, green starboard, white tail strobe.
        let lights: [(SIMD3<Float>, UIColor)] = [(SIMD3<Float>(-1.05, -0.2, 0.3), .red),
                                                 (SIMD3<Float>(1.05, -0.2, 0.3), .green),
                                                 (SIMD3<Float>(0, 1.5, -5.6), .white)]
        for (position, color) in lights {
            let lamp = SCNNode(geometry: SCNSphere(radius: 0.14))
            let material = SCNMaterial()
            material.lightingModel = .constant
            material.diffuse.contents = UIColor.black
            material.emission.contents = color
            lamp.geometry?.firstMaterial = material
            lamp.simdPosition = position
            lamp.castsShadow = false
            node.addChildNode(lamp)
            navLights.append(lamp)
        }
        node.isHidden = true
        beam.isHidden = true
        pool.isHidden = true
        scene.rootNode.addChildNode(node)
        scene.rootNode.addChildNode(beam)
        scene.rootNode.addChildNode(pool)
    }

    /// Everything it draws, for shader / texture warm-up at load.
    var warmupNodes: [SCNNode] { [node, beam, pool] }

    /// Shown (deep under the map) while the renderer prepares the scene at load,
    /// so its materials compile then rather than when it first flies in.
    func setWarmup(_ on: Bool) {
        guard !isActive else { return }
        if on {
            node.simdPosition = SIMD3<Float>(0, -500, 0)
            beam.simdPosition = SIMD3<Float>(0, -500, 0)
            pool.simdPosition = SIMD3<Float>(0, -500, 0)
        }
        node.isHidden = !on
        beam.isHidden = !on
        pool.isHidden = !on
    }

    func arrive(near point: SIMD3<Float>) {
        let angle = Float.random(in: 0 ..< 2 * Float.pi)
        node.simdPosition = point + SIMD3<Float>(cos(angle) * 160, altitude + 15, sin(angle) * 160)
        velocity = .zero
        isActive = true
        leaving = false
        node.isHidden = false
        print("[Police] air unit inbound")
    }

    func leave() {
        guard isActive else { return }
        leaving = true
    }

    /// Flies, spins the rotors, aims the light. Returns true if it can see the
    /// target (horizontal reach 75 m, `clear` line of sight).
    func update(deltaTime dt: Float, target: SIMD3<Float>, tracking: Bool, searchRadius: Float, night: Float,
                clear: (SIMD3<Float>, SIMD3<Float>) -> Bool) -> Bool {
        guard isActive else { return false }
        let now = CACurrentMediaTime()
        rotor.simdOrientation = simd_quatf(angle: Float((now * 28).truncatingRemainder(dividingBy: 2 * Double.pi)),
                                           axis: SIMD3<Float>(0, 1, 0))
        tailRotor.simdOrientation = simd_quatf(angle: Float((now * 40).truncatingRemainder(dividingBy: 2 * Double.pi)),
                                               axis: SIMD3<Float>(1, 0, 0))
        var goal: SIMD3<Float>
        if leaving {
            let away = simd_normalize(SIMD3<Float>(position.x - target.x, 0, position.z - target.z) + SIMD3<Float>(0.01, 0, 0))
            goal = position + away * 60 + SIMD3<Float>(0, 12, 0)
            if simd_distance(SIMD2<Float>(position.x, position.z), SIMD2<Float>(target.x, target.z)) > 260 {
                isActive = false
                node.isHidden = true
                beam.isHidden = true
                pool.isHidden = true
                return false
            }
        } else {
            orbit += dt * 0.22
            let r: Float = tracking ? 38 : max(searchRadius, 36)
            goal = target + SIMD3<Float>(cos(orbit) * r, altitude, sin(orbit) * r)
        }
        // Simple flight model: accelerate toward the goal, top speed 26 m/s, bank into turns.
        let toGoal = goal - position
        let desired = simd_length(toGoal) > 0.1 ? simd_normalize(toGoal) * min(simd_length(toGoal) * 0.6, 26) : .zero
        velocity += (desired - velocity) * min(1, dt * 1.4)
        node.simdPosition = position + velocity * dt
        let flat = SIMD3<Float>(velocity.x, 0, velocity.z)
        let lookDirection = simd_length(flat) > 1 ? simd_normalize(flat) : simd_normalize(SIMD3<Float>(target.x - position.x, 0, target.z - position.z) + SIMD3<Float>(0, 0, 0.001))
        let yaw = atan2(lookDirection.x, lookDirection.z)
        let pitch = min(simd_length(flat) / 26, 1) * 0.22
        node.simdOrientation = simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0)) * simd_quatf(angle: pitch, axis: SIMD3<Float>(1, 0, 0))

        // Can it see the target?
        losAge += dt
        if losAge > 0.3 {
            losAge = 0
            let reach = simd_distance(SIMD2<Float>(position.x, position.z), SIMD2<Float>(target.x, target.z))
            sees = !leaving && tracking && reach < 75 && clear(position - SIMD3<Float>(0, 1.5, 0), target + SIMD3<Float>(0, 0.6, 0))
        }

        // Searchlight: on the target when tracking, sweeping the zone when searching.
        sweep += dt * 0.7
        var aim = target
        if !tracking { aim += SIMD3<Float>(sin(sweep) * 14, 0, cos(sweep * 0.7) * 14) }
        lightPoint += (aim - lightPoint) * min(1, dt * 3)
        lightPoint.y = 0.05
        // The light only reads after dusk (in daylight it's invisible anyway).
        let lit = !leaving && night > 0.25
        strobe += dt
        navLights[2].isHidden = strobe.truncatingRemainder(dividingBy: 1.1) > 0.12
        let top = position - SIMD3<Float>(0, 1.2, -0.5)
        let span = lightPoint - top
        let length = simd_length(span)
        let axis = span / max(length, 0.01)
        // Camera distance from the cone: hide the beam when inside or close.
        let along = min(max(simd_dot(cameraPosition - top, axis), 0), length)
        let radiusThere = 0.15 + 4.35 * along / max(length, 0.01)
        let fromAxis = simd_distance(cameraPosition, top + axis * along)
        let beamVisible = lit && fromAxis > radiusThere + 3
        beam.isHidden = !beamVisible
        pool.isHidden = !lit
        if beamVisible {
            beam.simdPosition = top + span * 0.5
            beam.simdScale = SIMD3<Float>(1, length, 1)
            beam.simdOrientation = simd_quatf(from: SIMD3<Float>(0, -1, 0), to: axis)
            beamMaterial.diffuse.intensity = CGFloat(0.018 + 0.03 * night)
        }
        if lit {
            pool.simdPosition = lightPoint
            poolMaterial.diffuse.intensity = CGFloat(0.12 + 0.2 * night)
        }
        return sees
    }
}
