import Foundation
import SceneKit
import simd

/// Wanted level (0 … 5 stars) and the police response.
///
/// Crimes raise the level (seen ones count: shooting near people, assault,
/// killing, carjacking, a witnessed break-in). With no new crime and no patrol
/// car close by for a while, it drops one star at a time. From one star, VCPD
/// cruisers (the Buffalo STX, light bar on) drive at the player over the road
/// grid; stand still next to one on foot and you're busted.
///
/// Render thread only.
final class WantedSystem {
    enum Crime: String {
        case assault, gunfire, murder, carjack, breakIn
    }

    private(set) var stars = 0
    /// Seconds since the last crime or police contact.
    private(set) var calm: Float = 0
    /// Set for a few seconds after an arrest (HUD banner).
    private(set) var bustedTime: Float = 0
    /// The search phase: stars flash while the police have lost you.
    var isSearching: Bool { stars > 0 && calm > 8 }

    private var lastMurder: Float = -10
    private var clock: Float = 0
    private let decayAfter: Float = 26
    private let decayStep: Float = 13

    func report(_ crime: Crime, witnesses: Int) {
        let before = stars
        switch crime {
        case .gunfire:
            if witnesses > 0 { stars = max(stars, 1) }
        case .assault, .breakIn:
            if witnesses > 0 { stars = max(stars, 1) }
        case .carjack:
            stars = max(stars, 1)
        case .murder:
            // A killing spree escalates, but not faster than one star per 2.5 s.
            if clock - lastMurder > 2.5 { stars = min(stars + 1, 5); lastMurder = clock }
            stars = max(stars, 2)
        }
        if stars > 0 && (crime != .gunfire || witnesses > 0) { calm = 0 }
        if stars != before { print("[Wanted] \(crime.rawValue): \(before) -> \(stars) stars (\(witnesses) witnesses)") }
    }

    /// A police car is close and can see the player: the clock restarts.
    func policeContact() { calm = 0 }

    func update(deltaTime dt: Float) {
        clock += dt
        if bustedTime > 0 { bustedTime -= dt }
        guard stars > 0 else { calm = 0; return }
        calm += dt
        if calm > decayAfter {
            stars -= 1
            calm = decayAfter - decayStep
            print("[Wanted] lost them: \(stars) stars")
        }
    }

    func busted() {
        stars = 0
        calm = 0
        bustedTime = 3.5
        print("[Wanted] busted")
    }

    /// Screenshot tour / debugging.
    func debugSet(stars: Int) {
        self.stars = min(max(stars, 0), 5)
        calm = 0
    }
}

/// Cruisers chasing the player while wanted. Pooled: at most two exist, and an
/// idle one is taken out of the scene (node and physics behaviour) until needed.
final class PoliceDispatch {
    private final class Unit {
        let car: VehicleController
        var deployed = false
        var stuck: Float = 0
        var reverse: Float = 0
        var route: [Int] = []
        var routeAge: Float = 10
        var nearTime: Float = 0
        init(car: VehicleController) { self.car = car }
    }

    private unowned let world: GameWorld
    private let spec: VehicleSpec
    private let model: VehicleModelAsset?
    private var units: [Unit] = []

    init(world: GameWorld, spec: VehicleSpec, model: VehicleModelAsset?) {
        self.world = world
        self.spec = spec
        self.model = model
    }

    var deployedCount: Int { units.filter(\.deployed).count }

    /// Before physics. `player` is where the player (or their car) is; `onFoot`
    /// and `stillOnFoot` decide whether a nearby cruiser makes an arrest.
    func update(deltaTime dt: Float, wanted: WantedSystem, player: SIMD3<Float>, cameraForward: SIMD3<Float>,
                onFoot: Bool, stillOnFoot: Bool, onBusted: () -> Void) {
        let wantedUnits = wanted.stars == 0 ? 0 : (wanted.stars >= 3 ? 2 : 1)
        // Deploy.
        if deployedCount < wantedUnits, let unit = idleUnit() {
            deploy(unit, near: player, cameraForward: cameraForward)
        }
        for unit in units where unit.deployed {
            let position = unit.car.worldPosition
            let distance = simd_distance(SIMD2<Float>(position.x, position.z), SIMD2<Float>(player.x, player.z))
            if wanted.stars == 0 || deployedCount > wantedUnits {
                // Stand down: lights off, pull away, and vanish once out of sight.
                unit.car.setSiren(false)
                unit.car.input = VehicleInput(throttle: 0.4, brake: 0, steering: 0.2, handbrake: false)
                if distance > 70 || (distance > 35 && simd_dot(simd_normalize(position - player), cameraForward) < 0.2) {
                    stand(unit)
                }
                continue
            }
            if distance < 28 { wanted.policeContact() }
            drive(unit, toward: player, distance: distance, dt: dt)
            // Arrest: on foot, standing near a cruiser that has pulled up.
            if onFoot, stillOnFoot, distance < 7.5, abs(unit.car.speedKmh) < 6 {
                unit.nearTime += dt
                if unit.nearTime > 2.5 {
                    unit.nearTime = 0
                    onBusted()
                }
            } else {
                unit.nearTime = max(unit.nearTime - dt, 0)
            }
            // Fell off the world / far behind: bring it round again.
            if position.y < -20 || distance > 220 { deploy(unit, near: player, cameraForward: cameraForward) }
        }
    }

    /// Builds both cruisers (stashed, light bars made) so their first appearance
    /// doesn't stall a frame; returns their nodes for `SCNSceneRenderer.prepare`.
    func prepareUnits() -> [SCNNode] {
        while units.count < 2 { units.append(makeUnit()) }
        for unit in units {
            unit.car.setSiren(true)
            unit.car.setSiren(false)
        }
        return units.map { $0.car.node }
    }

    /// Everyone home (after an arrest).
    func standDownAll() {
        for unit in units where unit.deployed { stand(unit) }
    }

    // MARK: - Pool

    private func idleUnit() -> Unit? {
        if let idle = units.first(where: { !$0.deployed }) { return idle }
        guard units.count < 2 else { return nil }
        let unit = makeUnit()
        units.append(unit)
        return unit
    }

    private func makeUnit() -> Unit {
        let car = world.spawnVehicle(spec: spec, model: model, at: SIMD3<Float>(0, -300, 0), yaw: 0)
        car.isLocked = true
        car.isPolice = true
        world.stash(car)
        return Unit(car: car)
    }

    /// Puts the cruiser on a junction 55 – 95 m away, behind the camera if possible,
    /// pointing at the player.
    private func deploy(_ unit: Unit, near player: SIMD3<Float>, cameraForward: SIMD3<Float>) {
        guard let roads = world.roads else { return }
        var best: SIMD3<Float>?
        var bestScore = Float.greatestFiniteMagnitude
        for node in 0..<roads.nodeCount {
            let p = roads.position(of: node)
            let offset = SIMD3<Float>(p.x - player.x, 0, p.z - player.z)
            let d = simd_length(offset)
            guard d > 50, d < 100 else { continue }
            let inView = simd_dot(offset / d, cameraForward)
            let score = abs(d - 70) + max(inView, 0) * 60
            if score < bestScore { bestScore = score; best = p }
        }
        guard let spawn = best else { return }
        let toPlayer = player - spawn
        world.unstash(unit.car, at: SIMD3<Float>(spawn.x, 0, spawn.z), yaw: atan2(toPlayer.x, toPlayer.z))
        unit.car.setSiren(true)
        unit.deployed = true
        unit.stuck = 0
        unit.reverse = 0
        unit.routeAge = 10
        unit.nearTime = 0
        print("[Wanted] cruiser deployed \(Int(simd_length(toPlayer))) m away")
    }

    private func stand(_ unit: Unit) {
        unit.car.setSiren(false)
        unit.car.input = .neutral
        world.stash(unit.car)
        unit.deployed = false
    }

    // MARK: - Driving

    /// Junction to junction over the road grid (breadth-first), then straight at
    /// the player for the last stretch; backs out when wedged.
    private func drive(_ unit: Unit, toward player: SIMD3<Float>, distance: Float, dt: Float) {
        guard let roads = world.roads else { return }
        let car = unit.car
        let position = car.worldPosition
        let forward = car.forwardDirection
        let speed = abs(car.speedKmh)

        unit.routeAge += dt
        if distance > 32, unit.routeAge > 1.2 {
            unit.routeAge = 0
            unit.route = route(roads, from: nearestNode(roads, position), to: nearestNode(roads, player))
        }
        var waypoint = player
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
        } else if distance < 9 {
            input.brake = speed > 2 ? 1 : 0           // pull up next to the player
            input.steering = -max(min(angle * 1.6, 1), -1)
        } else {
            input.steering = -max(min(angle * 1.8, 1), -1)
            let sharp = abs(angle)
            input.throttle = sharp > 0.9 ? 0.35 : (sharp > 0.45 ? 0.6 : 0.85)
            if sharp > 1.1 && speed > 28 { input.throttle = 0; input.brake = 0.7 }
            if distance < 22 && speed > 35 { input.throttle = 0; input.brake = 0.5 }
            input.handbrake = sharp > 1.4 && speed > 30
            // Wedged against something: back out for a moment.
            if input.throttle > 0.3 && speed < 3 { unit.stuck += dt } else { unit.stuck = max(unit.stuck - dt * 2, 0) }
            if unit.stuck > 1.6 { unit.stuck = 0; unit.reverse = 1.3 }
        }
        car.input = input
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
