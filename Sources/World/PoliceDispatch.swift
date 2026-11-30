import Foundation
import SceneKit
import UIKit
import simd

/// The police response to `WantedSystem`, escalating with the stars:
///
/// | Stars | Response |
/// |---|---|
/// | 1 | one cruiser: investigates the scene, arrests on foot |
/// | 2 | two cruisers; they ram (PIT) a fleeing car |
/// | 3 | three cruisers, roadblocks ahead of a fleeing car, officers open fire |
/// | 4 | + spike strips at roadblocks, the helicopter with a searchlight |
/// | 5 | four cruisers; the helicopter shoots too |
/// | 6 | everything, the search zone covers most of the city |
///
/// Cruisers drive junction to junction over the road grid (breadth-first) and
/// straight in for the last stretch, back out when wedged, and do the search:
/// with the stars flashing they sweep random points in the red zone round the
/// last known position; a report without a description sends them to the scene.
/// Line of sight (a physics ray from the roof / the helicopter, blocked by
/// buildings) is what keeps or loses you.
///
/// Pooled: at most four chase cruisers, two roadblock cruisers and one
/// helicopter exist; idle ones leave the scene. Render thread only.
final class PoliceDispatch {
    private final class Unit {
        let car: VehicleController
        var deployed = false
        var stuck: Float = 0
        var reverse: Float = 0
        var route: [Int] = []
        var routeAge: Float = 10
        var patrolPoint = SIMD3<Float>(repeating: 0)
        var patrolAge: Float = 99
        var fireCooldown: Float = 1
        var sees = false
        var losAge: Float = 0
        var redeployCooldown: Float = 0
        init(car: VehicleController) { self.car = car }
    }

    private struct Roadblock {
        var center: SIMD3<Float>
        var axis: SIMD3<Float>       // the road's direction (the way the player comes)
        var spikes: Bool
        var age: Float = 0
    }

    private unowned let world: GameWorld
    private let spec: VehicleSpec
    private let model: VehicleModelAsset?
    private var units: [Unit] = []
    private var blockCars: [VehicleController] = []
    private var roadblock: Roadblock?
    private var roadblockCooldown: Float = 0
    private var spikeStrip: SCNNode?
    private(set) var helicopter: PoliceHelicopter?
    private var heliFireCooldown: Float = 2
    private var arrestTime: Float = 0
    private var lastStatus = WantedSystem.Status.clear
    /// New cruisers are built at most one per 0.75 s (building one, its first
    /// draw and its physics setup cost a frame or two; six at once stalled the chase).
    private var buildCooldown: Float = 0

    /// Set by GameWorld each frame (the searchlight hides when the camera is in its beam).
    var cameraPosition = SIMD3<Float>(repeating: 0) {
        didSet { helicopter?.cameraPosition = cameraPosition }
    }

    /// Outputs for the HUD, the wanted state and the minimap.
    private(set) var seesPlayer = false
    var activeCruisers: Int { units.filter(\.deployed).count + (roadblock == nil ? 0 : 2) }
    var helicopterActive: Bool { helicopter?.isActive ?? false }
    /// 0 … 1 while a cruiser is making an arrest (hands up).
    private(set) var arrestProgress: Float = 0

    init(world: GameWorld, spec: VehicleSpec, model: VehicleModelAsset?) {
        self.world = world
        // Pursuit tune: more power and a higher top speed than the parked
        // version, or a sports car leaves every cruiser behind.
        var pursuit = spec
        pursuit.maxEngineForce *= 1.4
        pursuit.topSpeedKmh = max(spec.topSpeedKmh * 1.3, 185)
        self.spec = pursuit
        self.model = model
    }

    /// Builds the whole pool at load: four cruisers, the two roadblock cars, the
    /// spike strip and the helicopter, all parked out of the scene. Building
    /// them mid-chase (geometry, physics vehicle, first-draw shader compiles)
    /// was the hitch every time police arrived, and it used to knock the
    /// quality governor down a tier.
    func prewarm() {
        while units.count < 4 {
            let car = world.spawnVehicle(spec: spec, model: model, at: SIMD3<Float>(0, -300, 0), yaw: 0)
            car.isLocked = true
            car.isPolice = true
            world.stash(car)
            units.append(Unit(car: car))
        }
        while blockCars.count < 2 {
            let car = world.spawnVehicle(spec: spec, model: model, at: SIMD3<Float>(0, -300, 0), yaw: 0)
            car.isPolice = true
            car.isLocked = true
            world.stash(car)
            blockCars.append(car)
        }
        if spikeStrip == nil { spikeStrip = makeSpikeStrip() }
        if helicopter == nil { helicopter = PoliceHelicopter(scene: world.scene) }
        // Light bars are built on first use: build them now, lit, for the warm-up.
        for car in units.map(\.car) + blockCars { car.setSiren(true) }
        helicopter?.setWarmup(true)
    }

    /// After the load-time prepare: bars off, helicopter hidden again.
    func finishWarmup() {
        for car in units.map(\.car) + blockCars { car.setSiren(false) }
        helicopter?.setWarmup(false)
    }

    /// Pooled nodes not in the scene (or hidden), for `SCNSceneRenderer.prepare` at load.
    var warmupNodes: [SCNNode] {
        units.map(\.car.node) + blockCars.map(\.node) + [spikeStrip].compactMap { $0 } + (helicopter?.warmupNodes ?? [])
    }

    /// Police positions (cruisers and the helicopter) for the minimap during Focus.
    func blips() -> [(position: SIMD3<Float>, forward: SIMD3<Float>, air: Bool)] {
        var list: [(position: SIMD3<Float>, forward: SIMD3<Float>, air: Bool)] =
            units.filter(\.deployed).map { ($0.car.worldPosition, $0.car.forwardDirection, false) }
        if roadblock != nil { list += blockCars.map { ($0.worldPosition, $0.forwardDirection, false) } }
        if let heli = helicopter, heli.isActive { list.append((heli.position, heli.forward, true)) }
        return list
    }

    // MARK: - Tick

    struct PlayerState {
        var position: SIMD3<Float>
        var forward: SIMD3<Float>
        var velocity: SIMD3<Float>
        var vehicle: (any Drivable)?
        var onFoot: Bool
        var standingStill: Bool
        var night: Float
    }

    /// Before physics. Calls `onShot(damage, from)` for every police bullet that
    /// hits the player and `onBusted()` when an arrest completes.
    func update(deltaTime dt: Float, wanted: WantedSystem, player: PlayerState, cameraForward: SIMD3<Float>,
                onShot: (Float, SIMD3<Float>) -> Void, onBusted: () -> Void) {
        let stars = wanted.stars
        let active = wanted.status != .clear && wanted.status != .cooling
        let wantedUnits = active ? [0, 1, 2, 3, 3, 4, 4][min(stars, 6)] : 0
        let chest = player.position + SIMD3<Float>(0, player.onFoot ? 0.5 : 0.9, 0)
        buildCooldown -= dt
        // From three stars, get the two roadblock cars ready ahead of time (one at a time).
        if active, stars >= 3, blockCars.count < 2, buildCooldown <= 0, deployedCount >= wantedUnits {
            buildCooldown = 0.75
            let car = world.spawnVehicle(spec: spec, model: model, at: SIMD3<Float>(0, -300, 0), yaw: 0)
            car.isPolice = true
            car.isLocked = true
            world.stash(car)
            blockCars.append(car)
        }
        // Lost you: everyone heads for the last known position first, then sweeps the zone.
        if wanted.status != lastStatus {
            if wanted.status == .searching {
                for unit in units where unit.deployed { aim(unit, at: wanted.lastKnown) }
            }
            lastStatus = wanted.status
        }

        // Deploy (one per frame) and stand down.
        if deployedCount < wantedUnits, let unit = idleUnit() {
            deploy(unit, near: wanted.status == .reported ? wanted.lastKnown : player.position,
                   cameraForward: cameraForward)
        }
        seesPlayer = false
        var arresting = false
        for unit in units where unit.deployed {
            let position = unit.car.worldPosition
            let distance = simd_distance(SIMD2<Float>(position.x, position.z), SIMD2<Float>(player.position.x, player.position.z))
            if !active || deployedCount > wantedUnits {
                unit.car.setSiren(false)
                unit.car.input = VehicleInput(throttle: 0.4, brake: 0, steering: 0.15, handbrake: false)
                if distance > 70 || (distance > 35 && simd_dot(simd_normalize(position - player.position), cameraForward) < 0.2) {
                    stand(unit)
                }
                continue
            }
            // Line of sight, a few times a second per car.
            unit.losAge += dt
            if unit.losAge > 0.25 {
                unit.losAge = 0
                unit.sees = distance < 55 && clearLine(from: position + SIMD3<Float>(0, 1.6, 0), to: chest)
            }
            if unit.sees { seesPlayer = true }

            switch wanted.status {
            case .reported:
                patrol(unit, around: wanted.lastKnown, radius: 22, dt: dt, speed: 0.55)
            case .searching:
                patrol(unit, around: wanted.lastKnown, radius: wanted.zoneRadius * 0.7, dt: dt, speed: 0.75)
            default:
                chase(unit, player: player, distance: distance, stars: stars, dt: dt)
            }

            // Arrest (one or two stars): pulled up beside you on foot, you're not running.
            if stars <= 2, wanted.status == .seen, player.onFoot, player.standingStill, distance < 8,
               abs(unit.car.speedKmh) < 6 {
                arresting = true
            }
            // Officers fire from three stars (from the car, when stopped or slow).
            unit.fireCooldown -= dt
            if stars >= 3, unit.sees, distance < 32, abs(unit.car.speedKmh) < 18, unit.fireCooldown <= 0 {
                unit.fireCooldown = Float.random(in: 0.6 ... 1.1)
                let toPlayer = simd_normalize(chest - position)
                let muzzle = position + SIMD3<Float>(0, 1.25, 0) + toPlayer * 1.2
                var hitChance = max(0.2, 0.72 - distance * 0.016)
                if !player.onFoot { hitChance *= 0.55 }
                let hit = Float.random(in: 0 ... 1) < hitChance
                world.combat.policeShot(from: muzzle, at: chest, hit: hit, physicsWorld: world.scene.physicsWorld)
                if hit { onShot(player.onFoot ? 8 : 5, muzzle) }
            }
            // Fallen hopelessly behind a fast car (and out of sight): re-enter the
            // chase from a junction near the player instead of trailing forever.
            unit.redeployCooldown -= dt
            let behindCamera = simd_dot(simd_normalize(position - player.position + SIMD3<Float>(0, 0.001, 0)),
                                        cameraForward) < -0.2
            let lagging = player.vehicle != nil && distance > 110 && behindCamera && !unit.sees
                && unit.redeployCooldown <= 0 && wanted.status == .seen
            if position.y < -20 || distance > 230 || lagging {
                unit.redeployCooldown = 8
                deploy(unit, near: player.position, cameraForward: cameraForward)
            }
        }
        arrestTime = arresting ? arrestTime + dt : max(arrestTime - dt * 2, 0)
        arrestProgress = min(arrestTime / 2.5, 1)
        if arrestTime > 2.5 {
            arrestTime = 0
            arrestProgress = 0
            onBusted()
            return
        }

        updateRoadblock(dt: dt, wanted: wanted, player: player)
        updateHelicopter(dt: dt, wanted: wanted, player: player, chest: chest, onShot: onShot)
    }

    /// Everyone home (after an arrest or a death).
    func standDownAll() {
        for unit in units where unit.deployed { stand(unit) }
        clearRoadblock()
        helicopter?.leave()
    }

    // MARK: - Driving

    private var deployedCount: Int { units.filter(\.deployed).count }

    private func chase(_ unit: Unit, player: PlayerState, distance: Float, stars: Int, dt: Float) {
        var target = player.position
        var ram = false
        if let vehicle = player.vehicle, stars >= 2, distance < 25 {
            // PIT: aim for the rear quarter of the fleeing car and hit it.
            let forward = vehicle.forwardDirection
            let right = SIMD3<Float>(forward.z, 0, -forward.x)
            let side: Float = simd_dot(unit.car.worldPosition - player.position, right) >= 0 ? 1 : -1
            target = player.position - forward * 1.8 + right * side * 0.9 + player.velocity * 0.35
            ram = true
        }
        let stopDistance: Float = player.onFoot ? (stars >= 3 ? 15 : 8) : 0
        drive(unit, toward: target, distance: distance, stopAt: stopDistance, ram: ram, throttleScale: 1, dt: dt)
    }

    /// Sweeps random points inside the zone (or the crime scene).
    private func patrol(_ unit: Unit, around center: SIMD3<Float>, radius: Float, dt: Float, speed: Float) {
        unit.patrolAge += dt
        let position = unit.car.worldPosition
        if unit.patrolAge > 12 || simd_distance(position, unit.patrolPoint) < 9 {
            unit.patrolAge = 0
            let angle = Float.random(in: 0 ..< 2 * Float.pi)
            let r = Float.random(in: 0.2 ... 1) * radius
            unit.patrolPoint = center + SIMD3<Float>(cos(angle) * r, 0, sin(angle) * r)
            unit.routeAge = 10
        }
        let distance = simd_distance(SIMD2<Float>(position.x, position.z), SIMD2<Float>(unit.patrolPoint.x, unit.patrolPoint.z))
        drive(unit, toward: unit.patrolPoint, distance: distance, stopAt: 0, ram: false, throttleScale: speed, dt: dt)
    }

    /// Junction to junction over the road grid, then straight in; backs out when wedged.
    private func drive(_ unit: Unit, toward goal: SIMD3<Float>, distance: Float, stopAt: Float, ram: Bool,
                       throttleScale: Float, dt: Float) {
        guard let roads = world.roads else { return }
        let car = unit.car
        let position = car.worldPosition
        let forward = car.forwardDirection
        let speed = abs(car.speedKmh)

        unit.routeAge += dt
        if distance > 32, unit.routeAge > 1.2 {
            unit.routeAge = 0
            unit.route = route(roads, from: nearestNode(roads, position), to: nearestNode(roads, goal))
        }
        var waypoint = goal
        if distance > 32 {
            while let first = unit.route.first {
                let p = roads.position(of: first)
                if simd_distance(SIMD2<Float>(p.x, p.z), SIMD2<Float>(position.x, position.z)) < 9 && unit.route.count > 1 {
                    unit.route.removeFirst()
                } else {
                    waypoint = p
                    break
                }
            }
        }
        var desired = waypoint - position
        desired.y = 0
        let length = simd_length(desired)
        desired = length > 0.01 ? desired / length : forward
        let angle = atan2(simd_cross(forward, desired).y, simd_dot(forward, desired))   // + = to the left

        var input = VehicleInput()
        if unit.reverse > 0 {
            unit.reverse -= dt
            input.brake = 1
            input.steering = angle > 0 ? 0.8 : -0.8
        } else if stopAt > 0 && distance < stopAt {
            input.brake = speed > 2 ? 1 : 0           // pull up short of the player
            input.steering = -max(min(angle * 1.6, 1), -1)
        } else {
            input.steering = -max(min(angle * 1.8, 1), -1)
            let sharp = abs(angle)
            input.throttle = (sharp > 0.9 ? 0.35 : (sharp > 0.45 ? 0.6 : 0.9)) * throttleScale
            if ram && sharp < 0.5 { input.throttle = 1 }
            if !ram {
                if sharp > 1.1 && speed > 28 { input.throttle = 0; input.brake = 0.7 }
                if stopAt > 0 && distance < stopAt + 14 && speed > 35 { input.throttle = 0; input.brake = 0.5 }
            }
            input.handbrake = sharp > 1.4 && speed > 30
            if input.throttle > 0.3 && speed < 3 { unit.stuck += dt } else { unit.stuck = max(unit.stuck - dt * 2, 0) }
            if unit.stuck > 1.6 { unit.stuck = 0; unit.reverse = 1.3 }
        }
        car.input = input
    }

    // MARK: - Roadblocks and spike strips

    private func updateRoadblock(dt: Float, wanted: WantedSystem, player: PlayerState) {
        roadblockCooldown -= dt
        if var block = roadblock {
            block.age += dt
            roadblock = block
            // Spikes: a car crossing the strip loses its tyres.
            if block.spikes, let vehicle = player.vehicle as? VehicleController {
                let local = vehicle.worldPosition - (block.center - block.axis * 7)
                let across = SIMD3<Float>(block.axis.z, 0, -block.axis.x)
                if abs(simd_dot(local, block.axis)) < 1.6, abs(simd_dot(local, across)) < 4.8, !vehicle.isPunctured {
                    vehicle.puncture()
                    print("[Police] spike strip: tyres gone")
                }
            }
            let passed = simd_dot(player.position - block.center, block.axis) > 40
            if passed || block.age > 50 || wanted.stars < 3 || wanted.status == .clear { clearRoadblock() }
            return
        }
        guard wanted.stars >= 3, wanted.status == .seen, roadblockCooldown <= 0, blockCars.count == 2,
              let vehicle = player.vehicle, abs(vehicle.speedKmh) > 25, let roads = world.roads else { return }
        // The next junction straight ahead, 70–160 m away, on the road the player is driving.
        let forward = player.forward
        let axis: SIMD3<Float> = abs(forward.x) > abs(forward.z) ? SIMD3<Float>(forward.x > 0 ? 1 : -1, 0, 0)
                                                                 : SIMD3<Float>(0, 0, forward.z > 0 ? 1 : -1)
        var best: SIMD3<Float>?
        var bestDistance = Float.greatestFiniteMagnitude
        for node in 0..<roads.nodeCount {
            let p = roads.position(of: node)
            let offset = SIMD3<Float>(p.x - player.position.x, 0, p.z - player.position.z)
            let along = simd_dot(offset, axis)
            let lateral = simd_length(offset - axis * along)
            guard along > 70, along < 160, lateral < 6 else { continue }
            if along < bestDistance { bestDistance = along; best = p }
        }
        guard let junction = best else { return }
        let center = junction + axis * 14
        // Never on top of another car (parked, traffic copies, other cruisers).
        let across = SIMD3<Float>(axis.z, 0, -axis.x)
        let slots = [center + across * 2.6, center - across * 2.6, center - axis * 7]
        let blocked = world.vehicles.vehicles.contains { other in
            other.node.parent != nil && other !== vehicle
                && slots.contains { simd_distance(SIMD2<Float>($0.x, $0.z), SIMD2<Float>(other.worldPosition.x, other.worldPosition.z)) < 5.5 }
        }
        if blocked {
            roadblockCooldown = 3
            return
        }
        placeRoadblock(at: center, axis: axis, spikes: wanted.stars >= 4)
    }

    private func placeRoadblock(at center: SIMD3<Float>, axis: SIMD3<Float>, spikes: Bool) {
        let across = SIMD3<Float>(axis.z, 0, -axis.x)
        let yaw = atan2(across.x, across.z) + 0.25          // angled across the road
        for (k, car) in blockCars.enumerated() {
            let side: Float = k == 0 ? 1 : -1
            world.unstash(car, at: center + across * side * 2.6 + axis * side * 0.6, yaw: yaw + (k == 0 ? 0 : Float.pi))
            car.input = VehicleInput(throttle: 0, brake: 1, steering: 0, handbrake: true)
            car.setSiren(true)
        }
        if spikes {
            let strip = spikeStrip ?? makeSpikeStrip()
            spikeStrip = strip
            strip.simdPosition = center - axis * 7 + SIMD3<Float>(0, 0.03, 0)
            strip.simdOrientation = simd_quatf(angle: atan2(axis.x, axis.z), axis: SIMD3<Float>(0, 1, 0))
            if strip.parent == nil { world.scene.rootNode.addChildNode(strip) }
        }
        roadblock = Roadblock(center: center, axis: axis, spikes: spikes)
        print("[Police] roadblock \(spikes ? "with spikes " : "")at \(Int(center.x)), \(Int(center.z))")
    }

    private func clearRoadblock() {
        guard roadblock != nil else { return }
        for car in blockCars {
            car.setSiren(false)
            world.stash(car)
        }
        spikeStrip?.removeFromParentNode()
        roadblock = nil
        roadblockCooldown = 18
    }

    /// A strip of steel spikes across both lanes (9 m wide).
    private func makeSpikeStrip() -> SCNNode {
        let strip = SCNNode()
        strip.name = "spikeStrip"
        let base = SCNMaterial()
        base.lightingModel = .physicallyBased
        base.diffuse.contents = UIColor(white: 0.08, alpha: 1)
        base.roughness.contents = 0.5
        let steel = SCNMaterial()
        steel.lightingModel = .physicallyBased
        steel.diffuse.contents = UIColor(white: 0.7, alpha: 1)
        steel.metalness.contents = 0.9
        steel.roughness.contents = 0.25
        let bar = SCNNode(geometry: SCNBox(width: 9, height: 0.04, length: 0.32, chamferRadius: 0.01))
        bar.geometry?.firstMaterial = base
        strip.addChildNode(bar)
        let spike = SCNPyramid(width: 0.07, height: 0.09, length: 0.07)
        spike.firstMaterial = steel
        for k in 0..<36 {
            let node = SCNNode(geometry: spike)
            node.simdPosition = SIMD3<Float>(-4.4 + Float(k) * 0.25, 0.02, k % 2 == 0 ? -0.08 : 0.08)
            node.castsShadow = false
            strip.addChildNode(node)
        }
        return strip
    }

    // MARK: - Helicopter

    private func updateHelicopter(dt: Float, wanted: WantedSystem, player: PlayerState, chest: SIMD3<Float>,
                                  onShot: (Float, SIMD3<Float>) -> Void) {
        let wanted4 = wanted.stars >= 4 && (wanted.status == .seen || wanted.status == .searching)
        if wanted4, helicopter == nil {
            helicopter = PoliceHelicopter(scene: world.scene)
        }
        guard let heli = helicopter else { return }
        if wanted4, !heli.isActive { heli.arrive(near: player.position) }
        if !wanted4, heli.isActive { heli.leave() }
        let sees = heli.update(deltaTime: dt, target: wanted.status == .seen ? player.position : wanted.lastKnown,
                               tracking: wanted.status == .seen, searchRadius: wanted.zoneRadius * 0.5,
                               night: player.night) { from, to in self.clearLine(from: from, to: to) }
        if sees && heli.isActive {
            seesPlayer = true
            heliFireCooldown -= dt
            if wanted.stars >= 5, heliFireCooldown <= 0 {
                heliFireCooldown = Float.random(in: 1.8 ... 2.8)
                let muzzle = heli.position - SIMD3<Float>(0, 1.4, 0)
                let hit = Float.random(in: 0 ... 1) < 0.35
                world.combat.policeShot(from: muzzle, at: chest, hit: hit, physicsWorld: world.scene.physicsWorld)
                if hit { onShot(player.onFoot ? 12 : 6, muzzle) }
            }
        }
    }

    // MARK: - Helpers

    private func clearLine(from: SIMD3<Float>, to: SIMD3<Float>) -> Bool {
        world.scene.physicsWorld.rayTestWithSegment(
            from: SCNVector3(from), to: SCNVector3(to),
            options: [.collisionBitMask: PhysicsCategory.world,
                      .searchMode: SCNPhysicsWorld.TestSearchMode.any.rawValue]).isEmpty
    }

    private func idleUnit() -> Unit? {
        if let idle = units.first(where: { !$0.deployed }) { return idle }
        guard units.count < 4, buildCooldown <= 0 else { return nil }
        buildCooldown = 0.75
        let car = world.spawnVehicle(spec: spec, model: model, at: SIMD3<Float>(0, -300, 0), yaw: 0)
        car.isLocked = true
        car.isPolice = true
        world.stash(car)
        let unit = Unit(car: car)
        units.append(unit)
        return unit
    }

    /// On a junction 50–100 m from `point`, behind the camera if possible, facing it.
    private func deploy(_ unit: Unit, near point: SIMD3<Float>, cameraForward: SIMD3<Float>) {
        guard let roads = world.roads else { return }
        var best: SIMD3<Float>?
        var bestScore = Float.greatestFiniteMagnitude
        let taken = units.filter { $0.deployed && $0 !== unit }.map { $0.car.worldPosition }
        for node in 0..<roads.nodeCount {
            let p = roads.position(of: node)
            let offset = SIMD3<Float>(p.x - point.x, 0, p.z - point.z)
            let d = simd_length(offset)
            guard d > 50, d < 100 else { continue }
            if taken.contains(where: { simd_distance($0, p) < 15 }) { continue }
            let inView = simd_dot(offset / d, cameraForward)
            let score = abs(d - 70) + max(inView, 0) * 60 + Float.random(in: 0 ... 8)
            if score < bestScore { bestScore = score; best = p }
        }
        guard let spawn = best else { return }
        let toPoint = point - spawn
        world.unstash(unit.car, at: SIMD3<Float>(spawn.x, 0, spawn.z), yaw: atan2(toPoint.x, toPoint.z))
        unit.car.setSiren(true)
        unit.deployed = true
        unit.stuck = 0
        unit.reverse = 0
        unit.sees = false
        aim(unit, at: point)
        print("[Police] cruiser deployed \(Int(simd_length(toPoint))) m away")
    }

    /// Sends a unit to (near) `point` before it starts sweeping.
    private func aim(_ unit: Unit, at point: SIMD3<Float>) {
        unit.patrolPoint = point + SIMD3<Float>(Float.random(in: -6 ... 6), 0, Float.random(in: -6 ... 6))
        unit.patrolAge = 0
        unit.routeAge = 10
    }

    private func stand(_ unit: Unit) {
        unit.car.setSiren(false)
        unit.car.input = .neutral
        world.stash(unit.car)
        unit.deployed = false
    }

    private func nearestNode(_ roads: RoadNetwork, _ p: SIMD3<Float>) -> Int {
        var best = 0
        var bestDistance = Float.greatestFiniteMagnitude
        for node in 0..<roads.nodeCount {
            let q = roads.position(of: node)
            let d = (q.x - p.x) * (q.x - p.x) + (q.z - p.z) * (q.z - p.z)
            if d < bestDistance { bestDistance = d; best = node }
        }
        return best
    }

    private func route(_ roads: RoadNetwork, from start: Int, to goal: Int) -> [Int] {
        guard start >= 0, goal >= 0, start != goal else { return goal >= 0 ? [goal] : [] }
        var previous = [Int](repeating: -1, count: roads.nodeCount)
        var queue = [start]
        previous[start] = start
        var head = 0
        while head < queue.count {
            let node = queue[head]
            head += 1
            if node == goal { break }
            for k in 0..<4 {
                let next = roads.neighbor(of: node, k)
                guard next >= 0, previous[next] < 0 else { continue }
                previous[next] = node
                queue.append(next)
            }
        }
        guard previous[goal] >= 0 else { return [] }
        var path = [goal]
        var node = goal
        while node != start {
            node = previous[node]
            path.append(node)
        }
        return Array(path.reversed().dropFirst())
    }
}
