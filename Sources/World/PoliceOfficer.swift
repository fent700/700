import Foundation
import SceneKit
import UIKit
import simd

/// A VCPD officer on foot: gets out of the cruiser, then (by the stars)
///
/// - one or two stars: walks up with the pistol raised and stops a few metres
///   short (the dispatch makes the arrest), runs after you if you run;
/// - three and up: never charges. Picks cover (the far side of the cruiser, a
///   crate, a barrier, a dumpster, a parked car, a container stack) that puts
///   something between them and you, runs to it, crouches, pops up to fire a
///   few rounds and ducks again; every so often moves up to cover a little
///   closer, so a standoff builds instead of a rush;
///
/// runs back and gets in when you drive off. Shootable (two body shots, or a
/// Focus chest shot; legs knock them down), and the second shot through the
/// glass kills an officer still in the car.
///
/// Uniform: one of the pedestrian characters with a recoloured material
/// (clothing → VCPD navy, skin kept), a cap and a pistol.
final class PoliceOfficer {
    enum State: Equatable {
        case inCar
        case exiting
        case toCover
        case cover
        case peeking
        case approaching
        case holding
        case chasing
        case returning
        case down
        case dead
    }

    struct Context {
        var dt: Float
        var time: Float
        var player: SIMD3<Float>
        var playerChest: SIMD3<Float>
        var playerOnFoot: Bool
        var stars: Int
        /// The cruiser (door positions, and cover behind it).
        var carPosition: SIMD3<Float>
        var carForward: SIMD3<Float>
        var carHalfWidth: Float
        var carHalfLength: Float
        /// Everyone heads back to the car.
        var recall: Bool
        var covers: [CoverPoint]
        var clearLine: (SIMD3<Float>, SIMD3<Float>) -> Bool
        var ground: (SIMD3<Float>) -> Float
        /// Fires at the player: muzzle, hit chance.
        var shoot: (SIMD3<Float>, Float) -> Void
        /// Far from the camera the skeleton isn't re-posed (nobody can see the detail).
        var camera = SIMD3<Float>(repeating: 0)
    }

    let root = SCNNode()
    private let rig: PedInstance
    private let blob = ContactShadow.make(width: 0.8, length: 0.8, height: 0.03)
    let seat: Int
    private(set) var state = State.inCar
    private(set) var position = SIMD3<Float>(0, -300, 0)
    private var yaw: Float = 0
    private(set) var health: Float = 100
    private var timer: Float = 0
    private var fireCooldown: Float = 0
    private var shotsThisPeek = 0
    private var coverPoint = SIMD3<Float>(repeating: 0)
    private var coverHeight: Float = 1
    private var coverFrom = SIMD3<Float>(repeating: 0)
    private var coverAge: Float = 0
    private var phase: Float = 0
    private var tumble: Float = 0
    private var tumbleAxis = SIMD3<Float>(1, 0, 0)
    private var fallVelocity = SIMD3<Float>(repeating: 0)
    /// Seconds since this officer last fired (threat indicator, HUD).
    private(set) var sinceShot: Float = 99

    var isOnFoot: Bool { state != .inCar }
    var isAlive: Bool { state != .dead }
    /// Upright and armed (Focus target, threat indicator).
    var isActive: Bool { state != .inCar && state != .dead && state != .down }
    var chest: SIMD3<Float> {
        position + SIMD3<Float>(0, state == .cover ? 0.85 : (state == .down || state == .dead ? 0.25 : 1.3), 0)
    }
    var legs: SIMD3<Float> { position + SIMD3<Float>(0, 0.55, 0) }
    var forward: SIMD3<Float> { SIMD3<Float>(sin(yaw), 0, cos(yaw)) }
    /// Close enough and upright to cuff the player (one or two stars).
    var canArrest: Bool { state == .holding || state == .approaching }

    init(model: PedModel, material: SCNMaterial, seat: Int) {
        self.seat = seat
        rig = model.makeInstance()
        rig.mesh.geometry?.materials = [material]
        root.name = "Officer"
        root.addChildNode(rig.node)
        root.addChildNode(blob)
        root.physicsBody = Mannequin.makeBody(radius: 0.3)
        root.isHidden = true
        root.simdPosition = position
        LightCategory.markNightLit(root)
        PoliceOfficer.dress(rig, model: model)
    }

    /// The pedestrian character's material in VCPD navy: clothing (anything
    /// that isn't a skin tone) takes the uniform colour, keeping its shading
    /// (folds, seams); skin and its texture stay as they are.
    static func uniform(from base: SCNMaterial) -> SCNMaterial {
        let material = (base.copy() as? SCNMaterial) ?? SCNMaterial()
        material.name = (base.name ?? "ped") + ".vcpd"
        var modifiers = material.shaderModifiers ?? [:]
        modifiers[.surface] = """
        float3 gdaC = _surface.diffuse.rgb;
        float gdaSkin = smoothstep(0.025, 0.09, gdaC.r - gdaC.g) * smoothstep(-0.01, 0.05, gdaC.g - gdaC.b)
                      * smoothstep(0.1, 0.22, gdaC.r) * (1.0 - smoothstep(0.38, 0.62, gdaC.r - gdaC.b));
        float gdaL = dot(gdaC, float3(0.299, 0.587, 0.114));
        float3 gdaNavy = float3(0.03, 0.05, 0.11) * (0.5 + 1.7 * gdaL);
        _surface.diffuse.rgb = mix(gdaNavy, gdaC, gdaSkin);
        _surface.roughness = mix(0.62, _surface.roughness, gdaSkin);
        """
        material.shaderModifiers = modifiers
        FocusHighlight.install(on: material, tint: FocusHighlight.police)
        return material
    }

    /// Cap on the head, pistol in the right hand.
    private static func dress(_ rig: PedInstance, model: PedModel) {
        let navy = SCNMaterial()
        navy.lightingModel = .physicallyBased
        navy.diffuse.contents = UIColor(red: 0.04, green: 0.06, blue: 0.13, alpha: 1)
        navy.roughness.contents = 0.6
        let black = SCNMaterial()
        black.lightingModel = .physicallyBased
        black.diffuse.contents = UIColor(white: 0.04, alpha: 1)
        black.metalness.contents = 0.6
        black.roughness.contents = 0.35
        let gold = SCNMaterial()
        gold.lightingModel = .physicallyBased
        gold.diffuse.contents = UIColor(red: 0.85, green: 0.66, blue: 0.25, alpha: 1)
        gold.metalness.contents = 1
        gold.roughness.contents = 0.3

        let neck = rig.joints[PedModel.Joint.neck.rawValue]
        let top = Float(model.geometry.boundingBox.max.y)
        let neckY = model.rest[PedModel.Joint.neck.rawValue].y
        let headTop = max(top - neckY, 0.18)
        let crown = SCNNode(geometry: SCNCylinder(radius: 0.102, height: 0.085))
        crown.geometry?.firstMaterial = navy
        crown.simdPosition = SIMD3<Float>(0, headTop - 0.035, 0.012)
        let brim = SCNNode(geometry: SCNCylinder(radius: 0.105, height: 0.012))
        brim.geometry?.firstMaterial = black
        brim.simdScale = SIMD3<Float>(0.95, 1, 0.75)
        brim.simdPosition = SIMD3<Float>(0, headTop - 0.075, 0.085)
        let badge = SCNNode(geometry: SCNBox(width: 0.035, height: 0.03, length: 0.006, chamferRadius: 0.004))
        badge.geometry?.firstMaterial = gold
        badge.simdPosition = SIMD3<Float>(0, headTop - 0.04, 0.112)
        for part in [crown, brim, badge] {
            part.castsShadow = true
            neck.addChildNode(part)
        }

        let wrist = rig.joints[PedModel.Joint.wristR.rawValue]
        let gun = SCNNode()
        let slide = SCNNode(geometry: SCNBox(width: 0.028, height: 0.17, length: 0.04, chamferRadius: 0.006))
        slide.geometry?.firstMaterial = black
        slide.simdPosition = SIMD3<Float>(0, -0.1, 0.035)
        let grip = SCNNode(geometry: SCNBox(width: 0.026, height: 0.05, length: 0.09, chamferRadius: 0.006))
        grip.geometry?.firstMaterial = black
        grip.simdPosition = SIMD3<Float>(0, -0.05, 0.0)
        gun.addChildNode(slide)
        gun.addChildNode(grip)
        wrist.addChildNode(gun)
    }

    // MARK: - Commands

    /// Out of the car door on `seat`'s side.
    func exit(car position: SIMD3<Float>, forward: SIMD3<Float>, halfWidth: Float, ground: Float) {
        guard state == .inCar else { return }
        let left = PoliceOfficer.left(of: forward)
        let side: Float = seat == 0 ? 1 : -1
        self.position = position + left * side * (halfWidth + 0.55) + forward * 0.3
        self.position.y = ground
        yaw = atan2(forward.x, forward.z)
        state = .exiting
        timer = 0.55
        health = 100
        root.isHidden = false
        setSolid(true)
        root.simdPosition = self.position
    }

    /// Back in the car (or the unit is stood down).
    func stowInCar() {
        state = .inCar
        root.isHidden = true
        setSolid(false)
        position = SIMD3<Float>(0, -300, 0)
        root.simdPosition = position
        tumble = 0
    }

    /// Revived for reuse (the unit is recycled).
    func reset() {
        stowInCar()
        health = 100
    }

    /// A round from the player. Returns true if it killed them.
    @discardableResult
    func hit(lethal: Bool, direction: SIMD3<Float>, damage: Float = 55) -> Bool {
        guard state != .dead else { return false }
        if state == .inCar {
            health -= damage
            if health <= 0 { state = .dead }
            return health <= 0
        }
        health -= lethal ? damage : 25
        let flat = simd_length(SIMD2<Float>(direction.x, direction.z)) > 1e-3
            ? simd_normalize(SIMD3<Float>(direction.x, 0, direction.z)) : forward * -1
        if health <= 0 || !lethal {
            fall(along: flat, dead: health <= 0)
        } else {
            // Winged: flinch back into cover.
            timer = 0
            if state == .peeking { state = .cover; timer = Float.random(in: 1.2 ... 2) }
        }
        return health <= 0
    }

    private func fall(along direction: SIMD3<Float>, dead: Bool) {
        state = dead ? .dead : .down
        timer = dead ? 0 : Float.random(in: 6 ... 9)
        tumbleAxis = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), direction))
        fallVelocity = direction * 1.6 + SIMD3<Float>(0, 1.2, 0)
        if dead { setSolid(false) }
    }

    private func setSolid(_ solid: Bool) {
        guard let body = root.physicsBody else { return }
        let category = solid ? PhysicsCategory.pedestrian : 0
        if body.categoryBitMask != category { body.categoryBitMask = category }
        let collision = solid ? Mannequin.bodyCollisionMask : 0
        if body.collisionBitMask != collision { body.collisionBitMask = collision }
    }

    // MARK: - Tick

    func update(_ c: Context) {
        guard state != .inCar else { return }
        let dt = c.dt
        sinceShot += dt
        timer -= dt
        coverAge += dt
        var toPlayer = c.player - position
        toPlayer.y = 0
        let distance = simd_length(toPlayer)
        let facing = distance > 0.05 ? toPlayer / distance : forward
        var speed: Float = 0
        var gesture = PedInstance.Gesture.aimGun

        if c.recall, state != .dead, state != .down, state != .returning {
            state = .returning
        }

        switch state {
        case .inCar:
            return
        case .exiting:
            turn(toward: facing, dt: dt, rate: 8)
            gesture = .none
            if timer <= 0 {
                if c.stars >= 3 {
                    chooseCover(c)
                } else {
                    state = .approaching
                }
            }
        case .toCover:
            let to = coverPoint - position
            let d = simd_length(SIMD2<Float>(to.x, to.z))
            if d < 0.25 {
                state = .cover
                timer = Float.random(in: 0.6 ... 1.6)
                gesture = coverHeight < 1.3 ? .crouchAim : .aimGun
            } else {
                let dir = SIMD3<Float>(to.x, 0, to.z) / d
                speed = min(4.2, d / max(dt, 1e-3))
                move(dir * speed * dt, c)
                turn(toward: dir, dt: dt, rate: 10)
                gesture = .none
            }
        case .cover:
            turn(toward: facing, dt: dt, rate: 6)
            gesture = coverHeight < 1.3 ? .crouchAim : .aimGun
            if c.stars < 3 {
                state = .approaching
            } else if timer <= 0 {
                // Cover no longer between us (they moved round it): find new cover.
                let shift = simd_distance(c.player, coverFrom)
                if shift > 7 || (coverAge > 9 && distance > 13 && Float.random(in: 0 ... 1) < 0.5) {
                    chooseCover(c)
                } else {
                    state = .peeking
                    timer = Float.random(in: 1.0 ... 1.7)
                    shotsThisPeek = 0
                    fireCooldown = Float.random(in: 0.25 ... 0.45)
                }
            }
        case .peeking:
            turn(toward: facing, dt: dt, rate: 10)
            fireCooldown -= dt
            if fireCooldown <= 0, shotsThisPeek < 3, distance < 45 {
                fireCooldown = Float.random(in: 0.38 ... 0.65)
                let muzzle = position + SIMD3<Float>(0, 1.38, 0) + facing * 0.55
                if c.clearLine(muzzle, c.playerChest) {
                    shotsThisPeek += 1
                    sinceShot = 0
                    c.shoot(muzzle, hitChance(distance: distance, c))
                } else {
                    timer = min(timer, 0.2)      // no shot from here
                    coverAge += 4
                }
            }
            if timer <= 0 {
                state = .cover
                timer = Float.random(in: 1.1 ... 2.4)
            }
        case .approaching:
            turn(toward: facing, dt: dt, rate: 8)
            if c.stars >= 3 { chooseCover(c); break }
            if distance > 9 {
                state = .chasing
            } else if distance > 4 {
                speed = 1.4
                move(facing * speed * dt, c)
            } else {
                state = .holding
            }
        case .holding:
            turn(toward: facing, dt: dt, rate: 8)
            if c.stars >= 3 { chooseCover(c) } else if distance > 5.5 { state = .approaching }
        case .chasing:
            turn(toward: facing, dt: dt, rate: 10)
            gesture = .none
            if distance > 3.6 {
                speed = 4.4
                move(facing * speed * dt, c)
            } else {
                state = c.stars >= 3 ? .peeking : .holding
                timer = 1.2
            }
            if c.stars >= 3, distance < 16 { chooseCover(c) }
        case .returning:
            let left = PoliceOfficer.left(of: c.carForward)
            let door = c.carPosition + left * (seat == 0 ? 1 : -1) * (c.carHalfWidth + 0.5)
            let to = door - position
            let d = simd_length(SIMD2<Float>(to.x, to.z))
            gesture = .none
            if d < 0.6 {
                stowInCar()
                return
            }
            let dir = SIMD3<Float>(to.x, 0, to.z) / max(d, 1e-3)
            speed = 4.3
            move(dir * min(speed * dt, d), c)
            turn(toward: dir, dt: dt, rate: 10)
        case .down:
            gesture = .none
            fallStep(dt, c)
            if timer <= 0 {
                tumble -= dt * 1.8
                if tumble <= 0 {
                    tumble = 0
                    state = c.stars >= 3 ? .cover : .approaching
                    timer = 0.5
                    if c.stars >= 3 { chooseCover(c) }
                }
            }
        case .dead:
            gesture = .none
            fallStep(dt, c)
        }

        if speed > 0.1 {
            phase = (phase + speed * dt * 2.9).truncatingRemainder(dividingBy: 2 * Float.pi)
        }
        rig.gesture = speed > 2.5 ? .none : gesture
        let stride: Float = speed > 0.1 ? (speed > 2.5 ? 1.55 : 0.8) : 0
        if simd_distance_squared(position, c.camera) < 65 * 65 {
            rig.pose(phase: phase, amount: tumble > 0.05 ? 0 : stride, time: c.time + Float(seat) * 1.3)
        }
        root.simdPosition = position + SIMD3<Float>(0, 0.18 * sin(tumble), 0)
        if blob.isHidden != (tumble > 0.05) { blob.isHidden = tumble > 0.05 }
        let heading = simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0))
        root.simdOrientation = tumble > 0.001 ? simd_quatf(angle: tumble, axis: tumbleAxis) * heading : heading
    }

    /// The car's left (driver's) side: +X when facing +Z.
    static func left(of forward: SIMD3<Float>) -> SIMD3<Float> { SIMD3<Float>(forward.z, 0, -forward.x) }

    private func fallStep(_ dt: Float, _ c: Context) {
        tumble = state == .down && timer <= 0 ? tumble : min(tumble + dt * 6, Float.pi / 2)
        fallVelocity.y -= 9.81 * dt
        var p = position + fallVelocity * dt
        let g = c.ground(p)
        if p.y <= g {
            p.y = g
            fallVelocity *= 0.5
            fallVelocity.y = 0
        }
        position = p
    }

    private func move(_ step: SIMD3<Float>, _ c: Context) {
        var p = position + step
        p.y = c.ground(p)
        position = p
    }

    private func turn(toward direction: SIMD3<Float>, dt: Float, rate: Float) {
        guard simd_length_squared(direction) > 1e-6 else { return }
        let target = atan2(direction.x, direction.z)
        var delta = (target - yaw).truncatingRemainder(dividingBy: 2 * Float.pi)
        if delta > Float.pi { delta -= 2 * Float.pi }
        if delta < -Float.pi { delta += 2 * Float.pi }
        yaw += delta * min(rate * dt, 1)
    }

    private func hitChance(distance: Float, _ c: Context) -> Float {
        var chance = max(0.08, 0.46 - distance * 0.014)
        if !c.playerOnFoot { chance *= 0.6 }
        if state == .peeking && shotsThisPeek == 1 { chance *= 0.7 }     // first round is a ranging shot
        return chance
    }

    /// Cover that puts something between us and the player, not too close to
    /// them (7–22 m), not far to run; the far side of our own cruiser if
    /// nothing better.
    private func chooseCover(_ c: Context) {
        var best: SIMD3<Float>?
        var bestHeight: Float = 1
        var bestScore = Float.greatestFiniteMagnitude
        func consider(center: SIMD3<Float>, radius: Float, height: Float) {
            var away = center - c.player
            away.y = 0
            let range = simd_length(away)
            guard range > 6, range < 26 else { return }
            away /= range
            let spot = center + away * (radius + 0.5)
            let run = simd_distance(spot, position)
            guard run < 22 else { return }
            let preferred: Float = 12
            var score = run * 1.0 + abs(range - preferred) * 0.6
            if height < 0.7 { score += 4 }
            // Move up a little at a time: never much closer than now.
            let now = simd_distance(position, c.player)
            if range < now - 7 { score += 8 }
            if score < bestScore {
                bestScore = score
                best = spot
                bestHeight = height
            }
        }
        for cover in c.covers where simd_distance_squared(cover.center, position) < 30 * 30 {
            consider(center: cover.center, radius: cover.radius, height: cover.height)
        }
        consider(center: c.carPosition, radius: c.carHalfWidth + 0.2, height: 1.35)
        coverFrom = c.player
        coverAge = 0
        if let best {
            coverPoint = SIMD3<Float>(best.x, c.ground(best), best.z)
            coverHeight = bestHeight
            state = .toCover
        } else {
            // Nothing usable: stand and fire from here.
            coverPoint = position
            coverHeight = 2
            state = .peeking
            timer = 1.4
            shotsThisPeek = 0
        }
    }
}
