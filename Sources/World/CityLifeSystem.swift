import Foundation
import SceneKit
import UIKit
import simd

/// Ambient city life: pooled AI traffic on the road graph and pooled
/// pedestrians on the sidewalks.
///
/// Everything is allocated once in `init` (12 cars, 20 pedestrians). Entities
/// are never created or destroyed while playing: when one drifts out of range
/// it is respawned somewhere else around the player, out of the camera's view
/// where possible, so the city looks continuously busy.
///
/// Traffic
/// - drives on the right along the `RoadNetwork` graph, with Bézier turns at junctions
/// - brakes for other AI cars, parked / player cars and the player on foot (cheap
///   analytic checks every frame) plus one physics raycast per frame, round-robin
///   across the pool, which catches anything else with a vehicle/player body
/// - respawns 90–150 m away once more than 160 m from the player
/// - kinematic physics bodies, so the player's car hits them properly
///
/// Pedestrians
/// - walk loops around block sidewalks, pause now and then, wait for the player
/// - zero heap allocations per frame: fixed-size value-type state in contiguous
///   storage, mutated in place; only scene-graph setters are called
/// - hidden beyond 75 m; legs only animate within 45 m and inside the view frustum
///
/// Runs on SceneKit's render thread (see `GameLoop`).
final class CityLifeSystem {
    struct Budget: Equatable {
        var traffic: Int
        var pedestrians: Int
    }

    static let trafficPoolSize = 12
    static let pedestrianPoolSize = 20

    // MARK: Tunables

    private let despawnRadius: Float = 160
    private let respawnDistance: ClosedRange<Float> = 90 ... 150
    private let intersectionMargin: Float = 7.5
    private let turnSpeed: Float = 5.5
    private let gapAhead: Float = 1.6
    private let pedestrianVisibleRadius: Float = 75
    private let pedestrianDespawnRadius: Float = 85
    private let pedestrianAnimateRadius: Float = 45
    private let pedestrianRespawnDistance: ClosedRange<Float> = 30 ... 70

    // MARK: State

    private struct Car {
        var active = false
        var from = 0
        var to = 0
        var next = 0
        /// On the curve through a junction (vs. a straight lane between junctions).
        var inJunction = false
        /// True if this junction leg is an actual turn (slower, wheels steer).
        var turning = false
        /// The junction at the end of the current straight leg is a turn.
        var upcomingTurn = false
        var p0 = SIMD3<Float>(repeating: 0)
        var p1 = SIMD3<Float>(repeating: 0)
        var p2 = SIMD3<Float>(repeating: 0)
        var length: Float = 1
        var t: Float = 0
        var speed: Float = 0
        var cruise: Float = 11
        var position = SIMD3<Float>(0, -200, 0)
        var forward = SIMD3<Float>(0, 0, 1)
        var blockedTime: Float = 0
        /// -1 clear, ≥ 0 waiting for that AI car, -2 waiting for something else.
        var blockedBy = -1
        var rayGap: Float = .greatestFiniteMagnitude
        var rayAge: Float = 10
        var wheelSpin: Float = 0
        var steer: Float = 0
        var turnSign: Float = 0
        var wheelRadius: Float = 0.35
        var halfLength: Float = 2.3
    }

    private struct Pedestrian {
        var active = false
        var block = 0
        var s: Float = 0
        var direction: Float = 1
        var speed: Float = 1.3
        var phase: Float = 0
        var pause: Float = 0
        var nextPause: Float = 20
        var yaw: Float = 0
        var position = SIMD3<Float>(0, -200, 0)
        var visible = true
    }

    private let roads: RoadNetwork
    private var rng: SeededGenerator
    private(set) var budget = Budget(traffic: 10, pedestrians: 18)

    private var cars = ContiguousArray<Car>()
    private var carNodes = ContiguousArray<SCNNode>()
    /// Four wheel nodes per car (FL, FR, RL, RR), flattened; nil for missing wheels.
    private var carWheels = ContiguousArray<SCNNode?>()
    private var rayCursor = 0
    private let rayOptions: [SCNPhysicsWorld.TestOption: Any] = [
        .collisionBitMask: NSNumber(value: PhysicsCategory.vehicle | PhysicsCategory.player),
        .searchMode: SCNPhysicsWorld.TestSearchMode.closest.rawValue
    ]

    private var pedestrians = ContiguousArray<Pedestrian>()
    private var pedestrianRoots = ContiguousArray<SCNNode>()
    private var pedestrianLeftLegs = ContiguousArray<SCNNode>()
    private var pedestrianRightLegs = ContiguousArray<SCNNode>()
    private var populated = false

    /// Root node of every pooled traffic car (for LOD registration).
    var trafficNodes: [SCNNode] { Array(carNodes) }

    var activeTraffic: Int { cars.reduce(0) { $0 + ($1.active ? 1 : 0) } }
    var activePedestrians: Int { pedestrians.reduce(0) { $0 + ($1.active ? 1 : 0) } }

    // MARK: - Setup

    init(scene: SCNScene, roads: RoadNetwork, vehicleModels: [VehicleModelAsset], seed: UInt64 = 0xC17E) {
        self.roads = roads
        rng = SeededGenerator(seed: seed)

        cars.reserveCapacity(CityLifeSystem.trafficPoolSize)
        carWheels.reserveCapacity(CityLifeSystem.trafficPoolSize * 4)
        let paints = [UIColor(red: 0.85, green: 0.15, blue: 0.2, alpha: 1), UIColor(white: 0.92, alpha: 1),
                      UIColor(red: 0.15, green: 0.3, blue: 0.7, alpha: 1), UIColor(white: 0.12, alpha: 1)]
        for index in 0..<CityLifeSystem.trafficPoolSize {
            let model = vehicleModels.isEmpty ? nil : vehicleModels[index % vehicleModels.count]
            let built = CityLifeSystem.makeCar(model: model, paint: paints[index % paints.count], index: index)
            var car = Car()
            car.wheelRadius = built.wheelRadius
            car.halfLength = built.halfLength
            car.cruise = Float.random(in: 9 ... 13, using: &rng)
            cars.append(car)
            carNodes.append(built.node)
            carWheels.append(contentsOf: built.wheels)
            built.node.simdPosition = SIMD3<Float>(0, -200, 0)
            built.node.isHidden = true
            scene.rootNode.addChildNode(built.node)
        }

        let outfits = Mannequin.makeOutfits()
        for index in 0..<CityLifeSystem.pedestrianPoolSize {
            let outfit = outfits[index % outfits.count]
            let root = SCNNode()
            root.name = "Pedestrian.\(index)"
            let body = SCNNode(geometry: outfit.body)
            body.castsShadow = true
            root.addChildNode(body)
            let left = SCNNode(geometry: outfit.leg)
            left.simdPosition = SIMD3<Float>(0.1, Mannequin.hipHeight, 0)
            left.castsShadow = true
            let right = SCNNode(geometry: outfit.leg)
            right.simdPosition = SIMD3<Float>(-0.1, Mannequin.hipHeight, 0)
            right.castsShadow = true
            root.addChildNode(left)
            root.addChildNode(right)
            root.simdScale = SIMD3<Float>(repeating: Float.random(in: 0.92 ... 1.08, using: &rng))
            root.simdPosition = SIMD3<Float>(0, -200, 0)
            root.isHidden = true
            scene.rootNode.addChildNode(root)

            var pedestrian = Pedestrian()
            pedestrian.speed = Float.random(in: 1.1 ... 1.6, using: &rng)
            pedestrian.nextPause = Float.random(in: 8 ... 40, using: &rng)
            pedestrian.visible = false
            pedestrians.append(pedestrian)
            pedestrianRoots.append(root)
            pedestrianLeftLegs.append(left)
            pedestrianRightLegs.append(right)
        }
    }

    /// Caps the number of active cars / pedestrians (thermal or memory pressure).
    /// Extra entities are parked out of sight; missing ones respawn over the next frames.
    func setBudget(_ newBudget: Budget) {
        budget = Budget(traffic: min(max(newBudget.traffic, 0), CityLifeSystem.trafficPoolSize),
                        pedestrians: min(max(newBudget.pedestrians, 0), CityLifeSystem.pedestrianPoolSize))
        for i in budget.traffic..<CityLifeSystem.trafficPoolSize where cars[i].active { parkCar(i) }
        for i in budget.pedestrians..<CityLifeSystem.pedestrianPoolSize where pedestrians[i].active { parkPedestrian(i) }
    }

    // MARK: - Traffic (before physics)

    /// - Parameters:
    ///   - focus: the player (or the car they drive)
    ///   - onFootPlayer: the player's position when walking, so cars stop for them
    func updateTraffic(deltaTime dt: Float, focus: SIMD3<Float>, cameraForward: SIMD3<Float>,
                       onFootPlayer: SIMD3<Float>?, vehicles: VehicleSystem, physicsWorld: SCNPhysicsWorld) {
        guard dt > 0 else { return }
        if !populated { populate(focus: focus, cameraForward: cameraForward) }

        // One raycast per frame, round-robin.
        rayCursor = (rayCursor + 1) % CityLifeSystem.trafficPoolSize
        if cars[rayCursor].active { castRay(rayCursor, physicsWorld: physicsWorld) }

        var spawnedThisFrame = false
        for i in 0..<CityLifeSystem.trafficPoolSize {
            if !cars[i].active {
                // Refill toward the budget, at most one spawn per frame.
                if i < budget.traffic, !spawnedThisFrame {
                    spawnedThisFrame = true
                    _ = spawnCar(i, focus: focus, cameraForward: cameraForward,
                                 distance: respawnDistance, preferHidden: true)
                }
                continue
            }
            driveCar(i, dt: dt, onFootPlayer: onFootPlayer, vehicles: vehicles)

            let offset = cars[i].position - focus
            let distance = simd_length(offset)
            let hidden = distance > 60 || simd_dot(offset / max(distance, 0.01), cameraForward) < 0.3
            let stuck = (cars[i].blockedTime > 6 && cars[i].blockedBy == -2 && hidden)
                || (cars[i].blockedTime > 15 && distance > 25)
            if distance > despawnRadius || stuck {
                if !spawnCar(i, focus: focus, cameraForward: cameraForward, distance: respawnDistance,
                             preferHidden: true) {
                    parkCar(i)
                }
                continue
            }
            placeCar(i, dt: dt)
        }
    }

    private func driveCar(_ i: Int, dt: Float, onFootPlayer: SIMD3<Float>?, vehicles: VehicleSystem) {
        let position = cars[i].position
        let forward = cars[i].forward
        let right = RoadNetwork.right(of: forward)
        let look = 8 + cars[i].speed * 1.8
        var gap = Float.greatestFiniteMagnitude
        var blocker = -1

        // Other AI cars in our lane ahead.
        for j in 0..<CityLifeSystem.trafficPoolSize where j != i && cars[j].active {
            let relative = cars[j].position - position
            let ahead = simd_dot(relative, forward)
            guard ahead > 0, ahead < look, abs(simd_dot(relative, right)) < 2.3 else { continue }
            // Two cars waiting for each other (crossing paths): the lower index goes first.
            if cars[j].blockedBy == i && i < j { continue }
            let g = ahead - cars[i].halfLength - cars[j].halfLength
            if g < gap { gap = g; blocker = j }
        }
        // Parked cars and the player's car.
        for vehicle in vehicles.vehicles {
            let relative = vehicle.worldPosition - position
            let ahead = simd_dot(relative, forward)
            // 2.0 m lateral: curb-parked cars (2.3 m from our lane) don't block us.
            guard ahead > 0, ahead < look, abs(simd_dot(relative, right)) < 2.0 else { continue }
            let g = ahead - cars[i].halfLength - 2.3
            if g < gap { gap = g; blocker = -2 }
        }
        // The player on foot.
        if let player = onFootPlayer {
            let relative = player - position
            let ahead = simd_dot(relative, forward)
            if ahead > 0, ahead < look, abs(simd_dot(relative, right)) < 1.6 {
                let g = ahead - cars[i].halfLength - 0.8
                if g < gap { gap = g; blocker = -2 }
            }
        }
        // Whatever the last raycast saw.
        cars[i].rayAge += dt
        if cars[i].rayAge < 0.8, cars[i].rayGap < gap {
            gap = cars[i].rayGap
            blocker = -2
        }

        var target = cars[i].turning ? turnSpeed : cars[i].cruise
        if !cars[i].inJunction && cars[i].upcomingTurn {
            let remaining = (1 - cars[i].t) * cars[i].length
            target = min(target, turnSpeed + remaining * 0.55)     // ease off into the turn
        }
        target = min(target, max(gap - gapAhead, 0) * 1.1)
        let rate: Float = target > cars[i].speed ? 2.8 : 9
        cars[i].speed += min(max(target - cars[i].speed, -rate * dt), rate * dt)
        cars[i].speed = max(cars[i].speed, 0)

        if target < cars[i].cruise * 0.5 && blocker != -1 {
            cars[i].blockedBy = blocker
        } else {
            cars[i].blockedBy = -1
        }
        if cars[i].speed < 0.3 && target < 0.5 {
            cars[i].blockedTime += dt
        } else {
            cars[i].blockedTime = 0
        }

        // Advance along the current leg.
        cars[i].t += cars[i].speed * dt / max(cars[i].length, 0.1)
        if cars[i].t >= 1 {
            let carry = (cars[i].t - 1) * cars[i].length
            if cars[i].inJunction {
                cars[i].from = cars[i].to
                cars[i].to = cars[i].next
                beginStraight(i)
            } else {
                beginJunction(i)
            }
            cars[i].t = min(carry / max(cars[i].length, 0.1), 0.95)
        }
        evaluate(i)
    }

    private func castRay(_ i: Int, physicsWorld: SCNPhysicsWorld) {
        let forward = cars[i].forward
        let look = 8 + cars[i].speed * 1.8
        let start = cars[i].position + forward * (cars[i].halfLength + 0.3) + SIMD3<Float>(0, 0.7, 0)
        let end = start + forward * look
        let hits = physicsWorld.rayTestWithSegment(from: SCNVector3(start), to: SCNVector3(end), options: rayOptions)
        if let hit = hits.first {
            let point = SIMD3<Float>(hit.worldCoordinates)
            cars[i].rayGap = simd_distance(point, start) - 0.3
        } else {
            cars[i].rayGap = .greatestFiniteMagnitude
        }
        cars[i].rayAge = 0
    }

    // MARK: Legs

    private func beginStraight(_ i: Int) {
        let a = roads.position(of: cars[i].from)
        let b = roads.position(of: cars[i].to)
        let direction = simd_normalize(b - a)
        let lane = RoadNetwork.right(of: direction) * roads.laneOffset
        cars[i].p0 = a + direction * intersectionMargin + lane
        cars[i].p2 = b - direction * intersectionMargin + lane
        cars[i].p1 = (cars[i].p0 + cars[i].p2) * 0.5
        cars[i].length = max(simd_distance(cars[i].p0, cars[i].p2), 0.5)
        cars[i].inJunction = false
        cars[i].turning = false
        cars[i].turnSign = 0
        cars[i].t = 0
        // Decide now where to go at the far junction, so the car can slow for a turn.
        let next = roads.nextNode(after: cars[i].to, from: cars[i].from, using: &rng)
        cars[i].next = next
        let outgoing = simd_normalize(roads.position(of: next) - b)
        cars[i].upcomingTurn = simd_dot(direction, outgoing) <= 0.9
    }

    /// The curve through the junction at `to`, from our lane into the lane toward `next`.
    private func beginJunction(_ i: Int) {
        let from = cars[i].from, at = cars[i].to
        let next = cars[i].next
        let center = roads.position(of: at)
        let incoming = simd_normalize(center - roads.position(of: from))
        let outgoing = simd_normalize(roads.position(of: next) - center)
        let laneIn = RoadNetwork.right(of: incoming) * roads.laneOffset
        let laneOut = RoadNetwork.right(of: outgoing) * roads.laneOffset
        let alignment = simd_dot(incoming, outgoing)

        cars[i].inJunction = true
        cars[i].p0 = center - incoming * intersectionMargin + laneIn
        cars[i].p2 = center + outgoing * intersectionMargin + laneOut
        if alignment > 0.9 {
            cars[i].p1 = (cars[i].p0 + cars[i].p2) * 0.5
        } else if alignment < -0.9 {
            cars[i].p1 = center + incoming * intersectionMargin * 0.8          // dead-end U-turn
        } else {
            cars[i].p1 = center + laneIn + laneOut                              // where the two lanes cross
        }
        cars[i].turning = alignment <= 0.9
        cars[i].turnSign = simd_cross(incoming, outgoing).y > 0 ? 1 : -1
        cars[i].length = max((simd_distance(cars[i].p0, cars[i].p2) + simd_distance(cars[i].p0, cars[i].p1)
                              + simd_distance(cars[i].p1, cars[i].p2)) * 0.5, 0.5)
        cars[i].t = 0
    }

    private func evaluate(_ i: Int) {
        let t = cars[i].t, u = 1 - t
        let p0 = cars[i].p0, p1 = cars[i].p1, p2 = cars[i].p2
        cars[i].position = u * u * p0 + 2 * u * t * p1 + t * t * p2
        let tangent = 2 * u * (p1 - p0) + 2 * t * (p2 - p1)
        let length = simd_length(tangent)
        if length > 1e-4 { cars[i].forward = tangent / length }
    }

    private func placeCar(_ i: Int, dt: Float) {
        let node = carNodes[i]
        node.simdPosition = cars[i].position
        node.simdOrientation = simd_quatf(angle: atan2(cars[i].forward.x, cars[i].forward.z),
                                          axis: SIMD3<Float>(0, 1, 0))

        cars[i].wheelSpin = (cars[i].wheelSpin + cars[i].speed * dt / max(cars[i].wheelRadius, 0.1))
            .truncatingRemainder(dividingBy: 2 * Float.pi)
        let steerTarget: Float = cars[i].turning ? cars[i].turnSign * 0.32 : 0
        cars[i].steer += (steerTarget - cars[i].steer) * smoothingFactor(8, dt)
        let spin = simd_quatf(angle: cars[i].wheelSpin, axis: SIMD3<Float>(1, 0, 0))
        let steer = simd_quatf(angle: cars[i].steer, axis: SIMD3<Float>(0, 1, 0))
        for k in 0..<4 {
            guard let wheel = carWheels[i * 4 + k] else { continue }
            wheel.simdOrientation = k < 2 ? steer * spin : spin
        }
    }

    // MARK: Spawning

    private func populate(focus: SIMD3<Float>, cameraForward: SIMD3<Float>) {
        populated = true
        for i in 0..<budget.traffic {
            _ = spawnCar(i, focus: focus, cameraForward: cameraForward, distance: 25 ... 150, preferHidden: false)
        }
        for i in 0..<budget.pedestrians {
            _ = spawnPedestrian(i, focus: focus, cameraForward: cameraForward, distance: 6 ... 70, preferHidden: false)
        }
    }

    /// Places car `i` on a random lane `distance` metres from `focus`, preferably
    /// where the camera isn't looking and never on top of another car.
    private func spawnCar(_ i: Int, focus: SIMD3<Float>, cameraForward: SIMD3<Float>,
                          distance: ClosedRange<Float>, preferHidden: Bool) -> Bool {
        candidates: for attempt in 0..<24 {
            let from = Int.random(in: 0..<roads.nodeCount, using: &rng)
            let to = roads.neighbor(of: from, Int.random(in: 0..<4, using: &rng))
            guard to >= 0 else { continue }
            cars[i].from = from
            cars[i].to = to
            beginStraight(i)
            cars[i].t = Float.random(in: 0.05 ... 0.9, using: &rng)
            evaluate(i)

            let offset = cars[i].position - focus
            let d = simd_length(offset)
            guard distance.contains(d) else { continue }
            if preferHidden && attempt < 18 && d < 125
                && simd_dot(offset / max(d, 0.01), cameraForward) > 0.35 { continue }
            for j in 0..<CityLifeSystem.trafficPoolSize where j != i && cars[j].active {
                if simd_distance(cars[j].position, cars[i].position) < 12 { continue candidates }
            }

            cars[i].active = true
            cars[i].speed = cars[i].cruise * 0.6
            cars[i].blockedTime = 0
            cars[i].blockedBy = -1
            cars[i].rayAge = 10
            carNodes[i].isHidden = false
            placeCar(i, dt: 0)
            return true
        }
        return false
    }

    private func parkCar(_ i: Int) {
        cars[i].active = false
        cars[i].speed = 0
        cars[i].position = SIMD3<Float>(0, -200, 0)
        carNodes[i].isHidden = true
        carNodes[i].simdPosition = cars[i].position
    }

    // MARK: - Pedestrians (after the camera moves)

    func updatePedestrians(deltaTime dt: Float, focus: SIMD3<Float>, cameraForward: SIMD3<Float>,
                           camera: SCNNode, renderer: (any SCNSceneRenderer)?) {
        guard dt > 0, populated else { return }
        var spawnedThisFrame = false
        for i in 0..<CityLifeSystem.pedestrianPoolSize {
            if !pedestrians[i].active {
                if i < budget.pedestrians, !spawnedThisFrame {
                    spawnedThisFrame = true
                    _ = spawnPedestrian(i, focus: focus, cameraForward: cameraForward,
                                        distance: pedestrianRespawnDistance, preferHidden: true)
                }
                continue
            }

            // Walk / pause.
            var moving = false
            if pedestrians[i].pause > 0 {
                pedestrians[i].pause -= dt
            } else {
                pedestrians[i].s += pedestrians[i].direction * pedestrians[i].speed * dt
                pedestrians[i].nextPause -= dt
                moving = true
                if pedestrians[i].nextPause <= 0 {
                    pedestrians[i].pause = Float.random(in: 1.5 ... 5, using: &rng)
                    pedestrians[i].nextPause = Float.random(in: 12 ... 40, using: &rng)
                }
            }

            let (local, along) = loopPoint(i)
            let center = roads.blockCenters[pedestrians[i].block]
            let facing = SIMD3<Float>(along.x, 0, along.y) * pedestrians[i].direction
            let position = SIMD3<Float>(center.x + local.x, roads.curbHeight, center.y + local.y)
            pedestrians[i].position = position

            // Wait for the player if they're right in front.
            let toPlayer = focus - position
            let ahead = simd_dot(toPlayer, facing)
            if moving, ahead > 0, ahead < 1.8, abs(simd_dot(toPlayer, RoadNetwork.right(of: facing))) < 0.8 {
                pedestrians[i].pause = max(pedestrians[i].pause, 0.6)
            }

            let distance = simd_distance(position, focus)
            if distance > pedestrianDespawnRadius {
                if !spawnPedestrian(i, focus: focus, cameraForward: cameraForward,
                                    distance: pedestrianRespawnDistance, preferHidden: true) {
                    parkPedestrian(i)
                }
                continue
            }

            let visible = distance < pedestrianVisibleRadius
            if visible != pedestrians[i].visible {
                pedestrians[i].visible = visible
                pedestrianRoots[i].isHidden = !visible
            }
            guard visible else { continue }

            let targetYaw = atan2(facing.x, facing.z)
            pedestrians[i].yaw += shortestAngle(from: pedestrians[i].yaw, to: targetYaw) * smoothingFactor(10, dt)
            let root = pedestrianRoots[i]

            var bob: Float = 0
            let inView = distance < pedestrianAnimateRadius
                && (renderer?.isNode(root, insideFrustumOf: camera) ?? true)
            if inView {
                if moving {
                    pedestrians[i].phase = (pedestrians[i].phase + pedestrians[i].speed * dt * 5.2)
                        .truncatingRemainder(dividingBy: 2 * Float.pi)
                }
                let swing = moving ? sin(pedestrians[i].phase) * 0.45 : 0
                bob = moving ? abs(cos(pedestrians[i].phase)) * 0.03 : 0
                pedestrianLeftLegs[i].simdOrientation = simd_quatf(angle: swing, axis: SIMD3<Float>(1, 0, 0))
                pedestrianRightLegs[i].simdOrientation = simd_quatf(angle: -swing, axis: SIMD3<Float>(1, 0, 0))
            }
            root.simdPosition = position + SIMD3<Float>(0, bob, 0)
            root.simdOrientation = simd_quatf(angle: pedestrians[i].yaw, axis: SIMD3<Float>(0, 1, 0))
        }
    }

    /// Position on pedestrian `i`'s block loop (relative to the block centre) and the
    /// loop's direction of travel there. Each walking direction keeps to its own side.
    private func loopPoint(_ i: Int) -> (SIMD2<Float>, SIMD2<Float>) {
        let half = roads.sidewalkPath + (pedestrians[i].direction > 0 ? 0.3 : -0.3)
        let side = 2 * half
        let perimeter = 4 * side
        var u = pedestrians[i].s.truncatingRemainder(dividingBy: perimeter)
        if u < 0 { u += perimeter }
        let segment = min(Int(u / side), 3)
        let a = u - Float(segment) * side - half
        switch segment {
        case 0: return (SIMD2<Float>(a, -half), SIMD2<Float>(1, 0))
        case 1: return (SIMD2<Float>(half, a), SIMD2<Float>(0, 1))
        case 2: return (SIMD2<Float>(-a, half), SIMD2<Float>(-1, 0))
        default: return (SIMD2<Float>(-half, -a), SIMD2<Float>(0, -1))
        }
    }

    private func spawnPedestrian(_ i: Int, focus: SIMD3<Float>, cameraForward: SIMD3<Float>,
                                 distance: ClosedRange<Float>, preferHidden: Bool) -> Bool {
        guard !roads.blockCenters.isEmpty else { return false }
        for attempt in 0..<16 {
            pedestrians[i].block = Int.random(in: 0..<roads.blockCenters.count, using: &rng)
            pedestrians[i].direction = Bool.random(using: &rng) ? 1 : -1
            pedestrians[i].s = Float.random(in: 0 ..< (8 * roads.sidewalkPath), using: &rng)
            let (local, along) = loopPoint(i)
            let center = roads.blockCenters[pedestrians[i].block]
            let position = SIMD3<Float>(center.x + local.x, roads.curbHeight, center.y + local.y)
            let offset = position - focus
            let d = simd_length(offset)
            guard distance.contains(d) else { continue }
            if preferHidden && attempt < 12 && simd_dot(offset / max(d, 0.01), cameraForward) > 0.4 { continue }

            pedestrians[i].active = true
            pedestrians[i].position = position
            pedestrians[i].pause = 0
            pedestrians[i].yaw = atan2(along.x * pedestrians[i].direction, along.y * pedestrians[i].direction)
            pedestrians[i].visible = d < pedestrianVisibleRadius
            let root = pedestrianRoots[i]
            root.isHidden = !pedestrians[i].visible
            root.simdPosition = position
            root.simdOrientation = simd_quatf(angle: pedestrians[i].yaw, axis: SIMD3<Float>(0, 1, 0))
            return true
        }
        return false
    }

    private func parkPedestrian(_ i: Int) {
        pedestrians[i].active = false
        pedestrians[i].visible = false
        pedestrianRoots[i].isHidden = true
        pedestrianRoots[i].simdPosition = SIMD3<Float>(0, -200, 0)
    }

    // MARK: - Minimap

    func writeBlips(to feed: MinimapFeed) {
        for i in 0..<CityLifeSystem.trafficPoolSize where cars[i].active {
            feed.add(cars[i].position, kind: .traffic)
        }
    }

    // MARK: - Car construction

    private struct BuiltCar {
        let node: SCNNode
        let wheels: [SCNNode?]
        let wheelRadius: Float
        let halfLength: Float
    }

    /// A traffic car: clone of a loaded model (shared geometry) on a kinematic body,
    /// or a simple boxy placeholder if no car models loaded.
    private static func makeCar(model: VehicleModelAsset?, paint: UIColor, index: Int) -> BuiltCar {
        let root = SCNNode()
        root.name = "Traffic.\(index)"
        var wheels: [SCNNode?] = [nil, nil, nil, nil]
        let extents: SIMD3<Float>
        let radius: Float
        let bodyLift: Float

        if let model {
            extents = model.bodyExtents
            radius = model.wheelRadius
            let lowestWheel = model.wheels.map { $0.center.y }.min() ?? -extents.y / 2
            bodyLift = model.wheels.count == 4 ? radius - lowestWheel : extents.y / 2 + 0.15
            let body = model.body.clone()
            body.simdPosition = SIMD3<Float>(0, bodyLift, 0)
            root.addChildNode(body)
            for (k, wheel) in model.wheels.prefix(4).enumerated() {
                let node = wheel.mesh.clone()
                node.simdPosition = wheel.center + SIMD3<Float>(0, bodyLift, 0)
                root.addChildNode(node)
                wheels[k] = node
            }
        } else {
            extents = SIMD3<Float>(1.8, 1.3, 4.3)
            radius = 0.33
            bodyLift = extents.y / 2 + 0.2
            let box = SCNBox(width: CGFloat(extents.x), height: CGFloat(extents.y), length: CGFloat(extents.z),
                             chamferRadius: 0.25)
            box.firstMaterial = PBRMaterialFactory.solid(paint, roughness: 0.3, metalness: 0.5)
            let body = SCNNode(geometry: box)
            body.simdPosition = SIMD3<Float>(0, bodyLift, 0)
            body.castsShadow = true
            root.addChildNode(body)
            let tyre = SCNCylinder(radius: CGFloat(radius), height: 0.24)
            tyre.firstMaterial = PBRMaterialFactory.solid(UIColor(white: 0.08, alpha: 1), roughness: 0.9)
            for k in 0..<4 {
                let holder = SCNNode()
                holder.simdPosition = SIMD3<Float>(k % 2 == 0 ? 0.85 : -0.85, radius, k < 2 ? 1.35 : -1.35)
                let mesh = SCNNode(geometry: tyre)
                mesh.simdEulerAngles = SIMD3<Float>(0, 0, Float.pi / 2)
                holder.addChildNode(mesh)
                root.addChildNode(holder)
                wheels[k] = holder
            }
        }

        // Kinematic: moved by us every frame, solid to the player and their car.
        let box = SCNBox(width: CGFloat(extents.x), height: CGFloat(extents.y), length: CGFloat(extents.z),
                         chamferRadius: 0)
        let shape = SCNPhysicsShape(shapes: [SCNPhysicsShape(geometry: box, options: nil)],
                                    transforms: [NSValue(scnMatrix4: SCNMatrix4MakeTranslation(0, bodyLift, 0))])
        let body = SCNPhysicsBody(type: .kinematic, shape: shape)
        body.categoryBitMask = PhysicsCategory.vehicle
        body.collisionBitMask = PhysicsCategory.player | PhysicsCategory.vehicle
        body.contactTestBitMask = 0
        root.physicsBody = body
        return BuiltCar(node: root, wheels: wheels, wheelRadius: radius, halfLength: extents.z / 2)
    }
}

// MARK: - Pedestrian geometry

/// Low-poly vertex-coloured people (~120 triangles): body (torso, arms, head,
/// hair) plus one leg mesh used for both legs, which swing from the hip.
/// One shared material, three draw calls per pedestrian.
enum Mannequin {
    static let hipHeight: Float = 0.9

    struct Outfit {
        let body: SCNGeometry
        let leg: SCNGeometry
    }

    private static let material: SCNMaterial = {
        let material = SCNMaterial()
        material.lightingModel = .physicallyBased
        material.diffuse.contents = UIColor.white      // multiplied by the vertex colours
        material.roughness.contents = NSNumber(value: 0.8)
        material.metalness.contents = NSNumber(value: 0.0)
        return material
    }()

    static func makeOutfits() -> [Outfit] {
        // Linear-light colours.
        let skins: [SIMD3<Float>] = [[0.62, 0.42, 0.32], [0.38, 0.22, 0.14], [0.8, 0.6, 0.48], [0.2, 0.11, 0.07]]
        let shirts: [SIMD3<Float>] = [[0.85, 0.85, 0.82], [0.9, 0.3, 0.25], [0.05, 0.45, 0.5], [0.95, 0.7, 0.1],
                                      [0.05, 0.08, 0.2], [0.9, 0.35, 0.55]]
        let trousers: [SIMD3<Float>] = [[0.07, 0.12, 0.25], [0.5, 0.42, 0.28], [0.03, 0.03, 0.03], [0.8, 0.78, 0.72]]
        let hair: [SIMD3<Float>] = [[0.04, 0.025, 0.015], [0.01, 0.01, 0.01], [0.55, 0.4, 0.15]]
        var outfits: [Outfit] = []
        for k in 0..<8 {
            let skin = skins[k % skins.count]
            let shorts = k % 3 == 1
            outfits.append(Outfit(body: body(shirt: shirts[k % shirts.count], skin: skin,
                                             hair: hair[k % hair.count], hips: trousers[k % trousers.count]),
                                  leg: leg(trousers: trousers[(k + 1) % trousers.count], skin: skin, shorts: shorts)))
        }
        return outfits
    }

    private static func body(shirt: SIMD3<Float>, skin: SIMD3<Float>, hair: SIMD3<Float>,
                             hips: SIMD3<Float>) -> SCNGeometry {
        var mesh = ColorMesh()
        mesh.box(center: [0, 0.96, 0], size: [0.36, 0.14, 0.22], color: hips)
        mesh.box(center: [0, 1.22, 0], size: [0.4, 0.42, 0.23], color: shirt)
        for side: Float in [-1, 1] {
            mesh.box(center: [side * 0.265, 1.32, 0], size: [0.12, 0.22, 0.14], color: shirt)
            mesh.box(center: [side * 0.265, 1.06, 0], size: [0.1, 0.32, 0.11], color: skin)
        }
        mesh.box(center: [0, 1.47, 0], size: [0.1, 0.06, 0.1], color: skin)
        mesh.box(center: [0, 1.6, 0.01], size: [0.2, 0.24, 0.22], color: skin)
        mesh.box(center: [0, 1.73, -0.01], size: [0.21, 0.05, 0.23], color: hair)
        mesh.box(center: [0, 1.64, -0.1], size: [0.21, 0.16, 0.04], color: hair)
        return mesh.geometry(material: material)
    }

    /// Hangs down from the hip pivot (origin).
    private static func leg(trousers: SIMD3<Float>, skin: SIMD3<Float>, shorts: Bool) -> SCNGeometry {
        var mesh = ColorMesh()
        if shorts {
            mesh.box(center: [0, -0.2, 0], size: [0.16, 0.4, 0.18], color: trousers)
            mesh.box(center: [0, -0.61, 0], size: [0.12, 0.42, 0.13], color: skin)
        } else {
            mesh.box(center: [0, -0.41, 0], size: [0.15, 0.82, 0.17], color: trousers)
        }
        mesh.box(center: [0, -0.86, 0.04], size: [0.14, 0.08, 0.26], color: [0.05, 0.05, 0.05])
        return mesh.geometry(material: material)
    }

    private struct ColorMesh {
        var positions: [Float] = []
        var normals: [Float] = []
        var colors: [Float] = []
        var indices: [UInt16] = []

        mutating func box(center: SIMD3<Float>, size: SIMD3<Float>, color: SIMD3<Float>) {
            let h = size / 2
            let faces: [(SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)] = [
                ([1, 0, 0], [0, 0, -1], [0, 1, 0]), ([-1, 0, 0], [0, 0, 1], [0, 1, 0]),
                ([0, 1, 0], [1, 0, 0], [0, 0, -1]), ([0, -1, 0], [1, 0, 0], [0, 0, 1]),
                ([0, 0, 1], [1, 0, 0], [0, 1, 0]), ([0, 0, -1], [-1, 0, 0], [0, 1, 0])
            ]
            for (normal, u, v) in faces {
                let base = UInt16(positions.count / 3)
                for (su, sv) in [(-1, -1), (1, -1), (1, 1), (-1, 1)] as [(Float, Float)] {
                    let p = center + (normal + u * su + v * sv) * h
                    positions.append(contentsOf: [p.x, p.y, p.z])
                    normals.append(contentsOf: [normal.x, normal.y, normal.z])
                    colors.append(contentsOf: [color.x, color.y, color.z, 1])
                }
                indices.append(contentsOf: [base, base + 1, base + 2, base, base + 2, base + 3])
            }
        }

        func geometry(material: SCNMaterial) -> SCNGeometry {
            let geometry = SCNGeometry(sources: [
                TriangleSoup.makeSource(positions, semantic: .vertex, components: 3),
                TriangleSoup.makeSource(normals, semantic: .normal, components: 3),
                TriangleSoup.makeSource(colors, semantic: .color, components: 4)
            ], elements: [SCNGeometryElement(indices: indices, primitiveType: .triangles)])
            geometry.materials = [material]
            return geometry
        }
    }
}
