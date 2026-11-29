import Foundation
import SceneKit
import UIKit
import simd

/// Resolves the player's attacks and draws their effects.
///
/// - Pistol: soft auto-aim at the person nearest the crosshair line (40 m, 14°
///   cone); a physics ray against buildings and cars decides whether the shot
///   gets there. Muzzle flash (a brief light), a tracer, a dust puff where it
///   lands. People hit go down for good; everyone near runs.
/// - Knife: a short slash (1.7 m, 70° arc), lethal.
/// - Fists: a jab (1.4 m); the person is knocked over, gets up and runs.
///
/// Crimes go to `WantedSystem`. Render thread only.
final class CombatSystem {
    enum Melee { case knife, fist }

    private let scene: SCNScene
    private let wanted: WantedSystem
    private weak var cityLife: CityLifeSystem?

    private let flash: SCNNode
    private var flashTime: Float = 0
    private var tracers: [(node: SCNNode, time: Float)] = []
    private var nextTracer = 0
    private var puffs: [(node: SCNNode, system: SCNParticleSystem)] = []
    private var nextPuff = 0

    init(scene: SCNScene, cityLife: CityLifeSystem?, wanted: WantedSystem) {
        self.scene = scene
        self.cityLife = cityLife
        self.wanted = wanted

        // Muzzle flash: a hot little star (emissive only: toggling a real light
        // would make SceneKit recompile every lit material in view).
        let flashMaterial = SCNMaterial()
        flashMaterial.lightingModel = .constant
        flashMaterial.diffuse.contents = UIColor(red: 1, green: 0.85, blue: 0.5, alpha: 1)
        flashMaterial.emission.contents = UIColor(red: 1, green: 0.8, blue: 0.4, alpha: 1)
        flashMaterial.blendMode = .add
        flashMaterial.writesToDepthBuffer = false
        flashMaterial.emission.intensity = 4
        let star = SCNNode(geometry: SCNSphere(radius: 0.07))
        star.geometry?.firstMaterial = flashMaterial
        star.castsShadow = false
        let halo = SCNNode(geometry: SCNPlane(width: 0.5, height: 0.5))
        let haloMaterial = SCNMaterial()
        haloMaterial.lightingModel = .constant
        haloMaterial.diffuse.contents = ProceduralTextures.radialGlow(size: 64)
        haloMaterial.blendMode = .add
        haloMaterial.writesToDepthBuffer = false
        haloMaterial.isDoubleSided = true
        halo.geometry?.firstMaterial = haloMaterial
        halo.castsShadow = false
        halo.constraints = [SCNBillboardConstraint()]
        flash = SCNNode()
        flash.addChildNode(star)
        flash.addChildNode(halo)
        flash.isHidden = true
        scene.rootNode.addChildNode(flash)

        // Tracers: unit-length thin cylinders stretched along each shot.
        let tracerMaterial = SCNMaterial()
        tracerMaterial.lightingModel = .constant
        tracerMaterial.diffuse.contents = UIColor(red: 1, green: 0.9, blue: 0.65, alpha: 0.85)
        tracerMaterial.emission.contents = UIColor(red: 1, green: 0.85, blue: 0.55, alpha: 1)
        tracerMaterial.blendMode = .add
        tracerMaterial.writesToDepthBuffer = false
        for _ in 0..<4 {
            let cylinder = SCNCylinder(radius: 0.011, height: 1)
            cylinder.radialSegmentCount = 6
            cylinder.firstMaterial = tracerMaterial
            let node = SCNNode(geometry: cylinder)
            node.castsShadow = false
            node.isHidden = true
            scene.rootNode.addChildNode(node)
            tracers.append((node, 0))
        }

        // Impact puffs (dust / chips): a small pool, replayed with reset().
        let dust = SCNParticleSystem()
        dust.birthRate = 260
        dust.emissionDuration = 0.08
        dust.loops = false
        dust.particleLifeSpan = 0.5
        dust.particleLifeSpanVariation = 0.2
        dust.particleSize = 0.05
        dust.particleSizeVariation = 0.03
        dust.particleVelocity = 2.2
        dust.particleVelocityVariation = 1.2
        dust.spreadingAngle = 70
        dust.particleColor = UIColor(white: 0.72, alpha: 0.9)
        dust.particleColorVariation = SCNVector4(0.02, 0.02, 0.08, 0.1)
        dust.acceleration = SCNVector3(0, -6, 0)
        dust.blendMode = .alpha
        dust.isAffectedByGravity = false
        dust.isLightingEnabled = false
        dust.particleColor = UIColor(white: 0.55, alpha: 0.85)
        let fade = CAKeyframeAnimation()
        fade.values = [1, 0.8, 0]
        fade.keyTimes = [0, 0.4, 1]
        dust.propertyControllers = [.opacity: SCNParticlePropertyController(animation: fade)]
        for _ in 0..<4 {
            guard let system = dust.copy() as? SCNParticleSystem else { continue }
            let node = SCNNode()
            node.simdPosition = SIMD3<Float>(0, -300, 0)
            node.addParticleSystem(system)
            scene.rootNode.addChildNode(node)
            puffs.append((node, system))
        }
    }

    /// Effect nodes (for shader pre-warming).
    var effectNodes: [SCNNode] { [flash] + tracers.map(\.node) + puffs.map(\.node) }

    // MARK: - Pistol

    /// One shot from `muzzle` toward `aimPoint` (already auto-aimed). Returns where it landed.
    @discardableResult
    func fire(from muzzle: SIMD3<Float>, toward aimPoint: SIMD3<Float>, target: Int?, shooter: SIMD3<Float>,
              physicsWorld: SCNPhysicsWorld) -> SIMD3<Float> {
        var direction = aimPoint - muzzle
        let aimDistance = simd_length(direction)
        direction = aimDistance > 0.01 ? direction / aimDistance : SIMD3<Float>(0, 0, 1)
        let reach: Float = 60
        let end = muzzle + direction * reach
        var impact = end
        var blockedAt = Float.greatestFiniteMagnitude
        let hits = physicsWorld.rayTestWithSegment(
            from: SCNVector3(muzzle), to: SCNVector3(end),
            options: [.collisionBitMask: PhysicsCategory.world | PhysicsCategory.vehicle,
                      .searchMode: SCNPhysicsWorld.TestSearchMode.closest.rawValue])
        if let hit = hits.first {
            impact = SIMD3<Float>(hit.worldCoordinates)
            blockedAt = simd_distance(impact, muzzle)
        }

        var killed = false
        if let target, aimDistance < blockedAt + 0.3 {
            impact = aimPoint
            cityLife?.hitPedestrian(target, direction: direction, force: 2.2, lethal: true, from: shooter)
            killed = true
        }

        showFlash(at: muzzle + direction * 0.12)
        showTracer(from: muzzle + direction * 0.15, to: impact)
        if !killed || blockedAt < .greatestFiniteMagnitude {
            puff(at: impact, normal: -direction)
        }

        let witnesses = cityLife?.pedestrianCount(near: shooter, radius: 30) ?? 0
        cityLife?.panic(around: shooter, radius: 28)
        if killed {
            wanted.report(.murder, witnesses: witnesses)
        } else {
            wanted.report(.gunfire, witnesses: witnesses)
        }
        return impact
    }

    // MARK: - Melee

    /// Strikes the person in front of `origin` (facing `forward`), if any. Returns true on a hit.
    @discardableResult
    func melee(_ kind: Melee, from origin: SIMD3<Float>, forward: SIMD3<Float>) -> Bool {
        let range: Float = kind == .knife ? 1.75 : 1.45
        let chest = origin + SIMD3<Float>(0, 1.2, 0)
        guard let life = cityLife,
              let target = life.aimTarget(from: chest, direction: simd_normalize(forward), maxDistance: range + 0.4,
                                          coneCos: cos(Float.pi * (kind == .knife ? 70 : 55) / 180)) else { return false }
        let lethal = kind == .knife
        life.hitPedestrian(target.index, direction: forward, force: lethal ? 1.8 : 3.6, lethal: lethal, from: origin)
        let witnesses = life.pedestrianCount(near: origin, radius: 20)
        life.panic(around: origin, radius: lethal ? 18 : 10)
        wanted.report(lethal ? .murder : .assault, witnesses: witnesses)
        return true
    }

    // MARK: - Effects

    func update(deltaTime dt: Float) {
        if flashTime > 0 {
            flashTime -= dt
            if flashTime <= 0 { flash.isHidden = true }
        }
        for k in tracers.indices where tracers[k].time > 0 {
            tracers[k].time -= dt
            if tracers[k].time <= 0 { tracers[k].node.isHidden = true }
        }
    }

    private func showFlash(at point: SIMD3<Float>) {
        flash.simdPosition = point
        flash.isHidden = false
        flashTime = 0.06
    }

    private func showTracer(from start: SIMD3<Float>, to end: SIMD3<Float>) {
        let length = simd_distance(start, end)
        guard length > 0.2 else { return }
        let node = tracers[nextTracer].node
        tracers[nextTracer].time = 0.07
        nextTracer = (nextTracer + 1) % tracers.count
        let direction = (end - start) / length
        node.simdPosition = (start + end) / 2
        node.simdScale = SIMD3<Float>(1, length, 1)
        node.simdOrientation = simd_quatf(from: SIMD3<Float>(0, 1, 0), to: direction)
        node.isHidden = false
    }

    private func puff(at point: SIMD3<Float>, normal: SIMD3<Float>) {
        guard !puffs.isEmpty else { return }
        let (node, system) = puffs[nextPuff]
        nextPuff = (nextPuff + 1) % puffs.count
        node.simdPosition = point
        system.emittingDirection = SCNVector3(normal)
        system.reset()
    }
}
