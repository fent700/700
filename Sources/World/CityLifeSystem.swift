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
/// - junctions are reserved: a car only enters when no car holding the junction
///   has a crossing path (`conflicts`, precomputed from the real curves); otherwise
///   it brakes to the stop line, just short of the zebra
/// - yields to pedestrians on either zebra it is about to cross
/// - speed follows v = √(2·a·d) toward every obstacle and stop line, so cars come
///   to a clean halt instead of an abrupt late stop
/// - brakes for other AI cars, parked / player cars, pedestrians on the road and
///   the player on foot, plus one physics raycast per frame (round-robin)
/// - kinematic while driving; a hard hit from a moving car swaps in a dynamic body
///   (`knock`) so it is shunted and spins away instead of acting like a wall, then
///   respawns elsewhere once it has settled out of view
///
/// Pedestrians
/// - kinematic capsule colliders: solid to the on-foot player, seen by traffic rays
/// - walk loops around block sidewalks, cross at zebras (waiting for a gap first)
/// - sidestep / dive out of the way of a car on a collision course, then stop and
///   walk back to the sidewalk; if hit anyway they're knocked down (ballistic tumble),
///   lie there, get up and walk back
/// - hidden beyond 75 m and outside the view frustum; legs only animate within 45 m
/// - zero heap allocations per frame: fixed-size value-type state, mutated in place
///
/// Runs on SceneKit's render thread (see `GameLoop`).
final class CityLifeSystem {
    struct Budget: Equatable {
        var traffic: Int
        var pedestrians: Int
    }

    static let trafficPoolSize = 14
    static let pedestrianPoolSize = 26

    // MARK: Tunables

    private let despawnRadius: Float = 160
    private let respawnDistance: ClosedRange<Float> = 90 ... 150
    private let intersectionMargin: Float = 7.5
    private let turnSpeed: Float = 5.5
    private let gapAhead: Float = 1.6
    /// Braking (m/s²) the approach profile is shaped for; harder only in emergencies.
    private let comfortBrake: Float = 4.2
    private let maxBrake: Float = 9
    private let acceleration: Float = 2.8
    private let pedestrianVisibleRadius: Float = 75
    private let pedestrianDespawnRadius: Float = 85
    private let pedestrianAnimateRadius: Float = 45
    private let pedestrianRespawnDistance: ClosedRange<Float> = 30 ... 70
    private let pedestrianRadius: Float = 0.3
    private let crossingSpeed: Float = 1.5
    private let crossingChance: Float = 0.4
    /// Vehicle speed (m/s) above which contact knocks a pedestrian down instead of nudging them.
    private let knockdownSpeed: Float = 2.5
    /// Closing speed (m/s) above which a car hitting an AI car shunts it out of its lane.
    private let shuntSpeed: Float = 2.0

    // MARK: State

    private enum CarMode: UInt8 {
        case driving
        /// Dynamic body, sliding / spinning after an impact.
        case knocked
    }

    private struct Car {
        var active = false
        var mode = CarMode.driving
        var from = 0
        var to = 0
        var next = 0
        /// On the curve through a junction (vs. a straight lane between junctions).
        var inJunction = false
        /// True if this junction leg is an actual turn (slower, wheels steer).
        var turning = false
        /// The junction at the end of the current straight leg is a turn.
        var upcomingTurn = false
        /// Direction indices (see `RoadNetwork.directionIndex`) into and out of the
        /// junction at `to` (straight leg) or the junction being crossed.
        var inDirection = 0
        var outDirection = 0
        /// Junction this car holds a reservation for, or -1.
        var reserved = -1
        var p0 = SIMD3<Float>(repeating: 0)
        var p1 = SIMD3<Float>(repeating: 0)
        var p2 = SIMD3<Float>(repeating: 0)
        var length: Float = 1
        var t: Float = 0
        var speed: Float = 0
        var cruise: Float = 11
        var position = SIMD3<Float>(0, -200, 0)
        var forward = SIMD3<Float>(0, 0, 1)
        var velocity = SIMD3<Float>(repeating: 0)
        var blockedTime: Float = 0
        /// -1 clear, ≥ 0 waiting for that AI car, -2 vehicle / player / ray hit,
        /// -3 pedestrian, -4 stop line (junction busy or zebra occupied).
        var blockedBy = -1
        var rayGap: Float = .greatestFiniteMagnitude
        var rayAge: Float = 10
        var wheelSpin: Float = 0
        var steer: Float = 0
        var turnSign: Float = 0
        var wheelRadius: Float = 0.35
        var halfLength: Float = 2.3
        var halfWidth: Float = 0.95
        var knockedTime: Float = 0
        var settledTime: Float = 0
        /// Shot through the glass: the car rolls to a stop and stays there.
        var driverDead = false
        var normalCruise: Float = 11

        var movement: Int { inDirection * 4 + outDirection }
    }

    private enum PedestrianMode: UInt8 {
        case walking
        case waitingToCross
        case crossing
        /// Quick sidestep / dive away from a car.
        case evading
        /// Standing still after evading.
        case stunned
        case knocked
        case recovering
        /// Walking back to the sidewalk loop.
        case returning
        /// Running away from gunfire, a fight or a carjacking.
        case fleeing
        /// Standing still on the phone to the police (see `WantedSystem.Call`).
        case calling
        /// A gun pointed at them: hands up (or cowering), facing the gun,
        /// until it's been off them for a moment, then they run.
        case surrendering
        /// Knocked back a step or two by a punch or a stab (still standing).
        case staggering
        /// Stabbed once: limping away, holding their side.
        case wounded
        /// Fists up, squaring up to the player and throwing punches.
        case fighting
    }

    private struct Pedestrian {
        var active = false
        var mode = PedestrianMode.walking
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
        var onRoad = false
        var lastSegment = -1
        var crossCooldown: Float = 0
        var timer: Float = 0
        // Crossing
        var crossStart = SIMD3<Float>(repeating: 0)
        var crossEnd = SIMD3<Float>(repeating: 0)
        var crossLength: Float = 1
        var crossProgress: Float = 0
        var crossJunction = -1
        var crossArm = 0
        var crossTargetBlock = 0
        var crossTargetS: Float = 0
        // Evade / knockdown / return
        var velocity = SIMD3<Float>(repeating: 0)
        var tumbleAxis = SIMD3<Float>(1, 0, 0)
        var tumble: Float = 0
        var target = SIMD3<Float>(repeating: 0)
        var targetS: Float = 0
        // Combat
        /// Down for good (shot / stabbed): lies where it fell until respawned.
        var dead = false
        /// After getting up (or straight away): run from `fleeFrom` for this long.
        var panic: Float = 0
        var fleeFrom = SIMD3<Float>(repeating: 0)
        // Melee and threats
        var health: Float = 100
        /// Stabbed once: the next stab drops them.
        var wounded = false
        /// Squares up when punched (decided at spawn, about 4 in 10).
        var fighter = false
        /// Cowers instead of raising their hands at gunpoint.
        var cowers = false
        var attackTimer: Float = 0
        /// ≥ 0 while throwing a punch (seconds into it).
        var punchTime: Float = -1
        var punchLanded = false
        var staggerTime: Float = 0
    }

    /// Something that can hit a pedestrian or shunt a traffic car this frame.
    private struct Threat {
        var position = SIMD3<Float>(repeating: 0)
        var forward = SIMD3<Float>(0, 0, 1)
        var velocity = SIMD3<Float>(repeating: 0)
        var halfWidth: Float = 0.9
        var halfLength: Float = 2.2
        /// Index into `VehicleSystem.vehicles`, or -1.
        var vehicle = -1
        /// Index of the AI car, or -1.
        var traffic = -1
    }

    private let roads: RoadNetwork
    private var rng: SeededGenerator
    private(set) var budget = Budget(traffic: 12, pedestrians: 20)

    private var cars = ContiguousArray<Car>()
    private var carNodes = ContiguousArray<SCNNode>()
    /// Collision shapes for each car's two bodies: kinematic while driving, dynamic once hit.
    private var kinematicShapes = ContiguousArray<SCNPhysicsShape>()
    private var dynamicShapes = ContiguousArray<SCNPhysicsShape>()
    /// Four wheel nodes per car (FL, FR, RL, RR), flattened; nil for missing wheels.
    private var carWheels = ContiguousArray<SCNNode?>()
    private var rayCursor = 0
    private let rayOptions: [SCNPhysicsWorld.TestOption: Any] = [
        .collisionBitMask: NSNumber(value: PhysicsCategory.vehicle | PhysicsCategory.player
                                    | PhysicsCategory.pedestrian),
        .searchMode: SCNPhysicsWorld.TestSearchMode.closest.rawValue
    ]
    /// [movement × 16 + movement]: true if the two junction paths come within a car's width.
    private let conflicts: [Bool]
    /// Four reservation slots per junction (car index or -1).
    private var junctionSlots: ContiguousArray<Int16>
    /// Pedestrians currently on each zebra, indexed junction × 4 + arm direction.
    private var crosswalkCounts: ContiguousArray<UInt8>

    private var pedestrians = ContiguousArray<Pedestrian>()
    private var pedestrianRoots = ContiguousArray<SCNNode>()
    /// Each person's soft contact shadow (hidden while they're down).
    private var pedestrianBlobs = ContiguousArray<SCNNode>()
    private var pedestrianLeftLegs = ContiguousArray<SCNNode>()
    private var pedestrianRightLegs = ContiguousArray<SCNNode>()
    /// Skinned character per pedestrian (nil: the built-in mannequin with swinging legs).
    private var pedestrianRigs = ContiguousArray<PedInstance?>()
    private var lifeTime: Float = 0
    private var threats = ContiguousArray<Threat>()
    private var populated = false
    /// AI cars the player is pulling the driver out of (held still).
    private var jackedCars = Set<Int>()
    /// Number of car models the traffic pool cycles through (car i uses model i % count).
    private var vehicleModelCount = 0

    /// Root node of every pooled traffic car (for LOD registration).
    var trafficNodes: [SCNNode] { Array(carNodes) }

    var activeTraffic: Int { cars.reduce(0) { $0 + ($1.active ? 1 : 0) } }
    var activePedestrians: Int { pedestrians.reduce(0) { $0 + ($1.active ? 1 : 0) } }
    /// Pedestrians within range but hidden because they're outside the view frustum (HUD `C`).
    private(set) var culledPedestrians = 0
    /// The player's position while on foot (people square up to it), nil in a car.
    var playerOnFoot: SIMD3<Float>?
    /// A pedestrian's punch landed on the player (from: the puncher's position).
    var onPunchPlayer: ((SIMD3<Float>) -> Void)?

    // MARK: - Setup

    init(scene: SCNScene, roads: RoadNetwork, vehicleModels: [VehicleModelAsset], pedModels: [PedModel] = [],
         seed: UInt64 = 0xC17E) {
        self.roads = roads
        rng = SeededGenerator(seed: seed)
        conflicts = CityLifeSystem.buildConflictTable(lane: roads.laneOffset, margin: 7.5)
        junctionSlots = ContiguousArray(repeating: -1, count: roads.nodeCount * 4)
        crosswalkCounts = ContiguousArray(repeating: 0, count: roads.nodeCount * 4)
        threats.reserveCapacity(CityLifeSystem.trafficPoolSize + 8)

        vehicleModelCount = vehicleModels.count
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
            car.halfWidth = built.halfWidth
            car.cruise = Float.random(in: 9 ... 13, using: &rng)
            cars.append(car)
            carNodes.append(built.node)
            kinematicShapes.append(built.kinematicShape)
            dynamicShapes.append(built.dynamicShape)
            carWheels.append(contentsOf: built.wheels)
            built.node.simdPosition = SIMD3<Float>(0, -200, 0)
            built.node.isHidden = true
            LightCategory.markNightLit(built.node)
            scene.rootNode.addChildNode(built.node)
        }

        let outfits = Mannequin.makeOutfits()
        for index in 0..<CityLifeSystem.pedestrianPoolSize {
            let outfit = outfits[index % outfits.count]
            let root = SCNNode()
            root.name = "Pedestrian.\(index)"
            let left = SCNNode(geometry: outfit.leg)
            let right = SCNNode(geometry: outfit.leg)
            if pedModels.isEmpty {
                let body = SCNNode(geometry: outfit.body)
                body.castsShadow = true
                root.addChildNode(body)
                left.simdPosition = SIMD3<Float>(0.1, Mannequin.hipHeight, 0)
                left.castsShadow = true
                right.simdPosition = SIMD3<Float>(-0.1, Mannequin.hipHeight, 0)
                right.castsShadow = true
                root.addChildNode(left)
                root.addChildNode(right)
                pedestrianRigs.append(nil)
                root.simdScale = SIMD3<Float>(repeating: Float.random(in: 0.92 ... 1.08, using: &rng))
            } else {
                // Real characters (tools/pedprep): already at their own heights.
                let character = pedModels[index % pedModels.count].makeInstance()
                root.addChildNode(character.node)
                pedestrianRigs.append(character)
                root.simdScale = SIMD3<Float>(repeating: Float.random(in: 0.96 ... 1.04, using: &rng))
            }
            let blob = ContactShadow.make(width: 0.8, length: 0.8, height: 0.03)
            root.addChildNode(blob)
            pedestrianBlobs.append(blob)
            root.simdPosition = SIMD3<Float>(0, -200, 0)
            root.isHidden = true
            root.physicsBody = Mannequin.makeBody(radius: pedestrianRadius)
            LightCategory.markNightLit(root)
            scene.rootNode.addChildNode(root)

            var pedestrian = Pedestrian()
            pedestrian.speed = Float.random(in: 1.1 ... 1.6, using: &rng)
            pedestrian.nextPause = Float.random(in: 8 ... 40, using: &rng)
            pedestrian.crossCooldown = Float.random(in: 0 ... 15, using: &rng)
            pedestrian.visible = false
            pedestrians.append(pedestrian)
            pedestrianRoots.append(root)
            pedestrianLeftLegs.append(left)
            pedestrianRightLegs.append(right)
        }

        #if DEBUG
        auditLanes()
        #endif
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
        gatherThreats(vehicles: vehicles, includeDrivingTraffic: false)

        // One raycast per frame, round-robin.
        rayCursor = (rayCursor + 1) % CityLifeSystem.trafficPoolSize
        if cars[rayCursor].active, cars[rayCursor].mode == .driving { castRay(rayCursor, physicsWorld: physicsWorld) }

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

            if cars[i].mode == .knocked {
                updateKnocked(i, dt: dt)
                let offset = cars[i].position - focus
                let distance = simd_length(offset)
                let hidden = distance > 60 || simd_dot(offset / max(distance, 0.01), cameraForward) < 0.3
                let settled = cars[i].knockedTime > 3 && cars[i].settledTime > 1.5
                if distance > despawnRadius || (settled && (hidden || distance > 45))
                    || (cars[i].knockedTime > 30 && distance > 20) {
                    restoreKinematic(i)
                    if !spawnCar(i, focus: focus, cameraForward: cameraForward, distance: respawnDistance,
                                 preferHidden: true) {
                        parkCar(i)
                    }
                }
                continue
            }

            if jackedCars.contains(i) {
                cars[i].speed = 0
                cars[i].velocity = .zero
                continue
            }
            driveCar(i, dt: dt, onFootPlayer: onFootPlayer, vehicles: vehicles)

            let offset = cars[i].position - focus
            let distance = simd_length(offset)
            let hidden = distance > 60 || simd_dot(offset / max(distance, 0.01), cameraForward) < 0.3
            let stuck = (cars[i].blockedTime > 6 && cars[i].blockedBy == -2 && hidden)
                || (cars[i].blockedTime > 15 && distance > 25)
            // Lanes never touch a curb (see `auditLanes`); this only guards against bad state.
            let offRoad = roads.isOnBlock(SIMD2<Float>(cars[i].position.x, cars[i].position.z), margin: -0.5)
            if distance > despawnRadius || stuck || offRoad {
                if !spawnCar(i, focus: focus, cameraForward: cameraForward, distance: respawnDistance,
                             preferHidden: true) {
                    parkCar(i)
                }
                continue
            }
            if impactThreat(for: i, dt: dt) {
                knock(i)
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
        let halfLength = cars[i].halfLength
        var gap = Float.greatestFiniteMagnitude
        var blocker = -1

        // Other AI cars in our lane ahead (knocked ones too, wherever they slid).
        for j in 0..<CityLifeSystem.trafficPoolSize where j != i && cars[j].active {
            let relative = cars[j].position - position
            let ahead = simd_dot(relative, forward)
            let lateralLimit = cars[j].mode == .knocked ? 1.2 + cars[j].halfLength : 2.3
            guard ahead > 0, ahead < look, abs(simd_dot(relative, right)) < lateralLimit else { continue }
            // Two cars waiting for each other (crossing paths): the lower index goes first.
            if cars[j].blockedBy == i && i < j { continue }
            let g = ahead - halfLength - cars[j].halfLength
            if g < gap { gap = g; blocker = j }
        }
        // Parked cars and the player's car.
        for vehicle in vehicles.vehicles where vehicle.node.parent != nil {
            let relative = vehicle.worldPosition - position
            let ahead = simd_dot(relative, forward)
            // 2.0 m lateral: curb-parked cars (2.3 m from our lane) don't block us.
            guard ahead > 0, ahead < look, abs(simd_dot(relative, right)) < 2.0 else { continue }
            let g = ahead - halfLength - 2.3
            if g < gap { gap = g; blocker = -2 }
        }
        // Pedestrians on the asphalt (crossing, walking back, knocked down).
        for j in 0..<CityLifeSystem.pedestrianPoolSize where pedestrians[j].active && pedestrians[j].onRoad {
            let relative = pedestrians[j].position - position
            let ahead = simd_dot(relative, forward)
            guard ahead > -halfLength, ahead < look,
                  abs(simd_dot(relative, right)) < cars[i].halfWidth + 0.9 else { continue }
            let g = ahead - halfLength - 0.6
            if g < gap { gap = g; blocker = -3 }
        }
        // The player on foot.
        if let player = onFootPlayer {
            let relative = player - position
            let ahead = simd_dot(relative, forward)
            if ahead > 0, ahead < look, abs(simd_dot(relative, right)) < 1.6 {
                let g = ahead - halfLength - 0.8
                if g < gap { gap = g; blocker = -2 }
            }
        }
        // Whatever the last raycast saw.
        cars[i].rayAge += dt
        if cars[i].rayAge < 0.8, cars[i].rayGap < gap {
            gap = cars[i].rayGap
            blocker = -2
        }

        // Stop line: junction reservation and zebra crossings.
        var clearance = gap - gapAhead
        if !cars[i].inJunction {
            let junction = cars[i].to
            let remaining = (1 - cars[i].t) * cars[i].length
            let toStopLine = remaining - (roads.stopLineOffset + halfLength - intersectionMargin)
            if cars[i].reserved != junction {
                let nearArm = cars[i].inDirection ^ 1
                let pedestriansWaiting = crosswalkCounts[junction * 4 + nearArm] > 0
                    || crosswalkCounts[junction * 4 + cars[i].outDirection] > 0
                let brakingDistance = cars[i].speed * cars[i].speed / (2 * comfortBrake) + 4
                // Past the line already (respawned there): commit rather than stop on the zebra.
                let committed = toStopLine < -0.5
                if (!pedestriansWaiting || committed) && toStopLine < brakingDistance {
                    _ = reserve(i, junction)
                }
                if cars[i].reserved != junction, toStopLine < clearance {
                    clearance = toStopLine
                    blocker = -4
                }
            }
        }

        var target = cars[i].turning ? turnSpeed : cars[i].cruise
        if !cars[i].inJunction && cars[i].upcomingTurn {
            let remaining = (1 - cars[i].t) * cars[i].length
            target = min(target, (turnSpeed * turnSpeed + 2 * comfortBrake * remaining).squareRoot())
        }
        let hasObstacle = clearance < .greatestFiniteMagnitude / 2
        if hasObstacle {
            target = min(target, (2 * comfortBrake * max(clearance, 0)).squareRoot())
        }

        // Accelerate gently; brake exactly as hard as the remaining distance needs.
        var rate = acceleration
        if target < cars[i].speed {
            rate = comfortBrake
            if hasObstacle {
                let needed = cars[i].speed * cars[i].speed / (2 * max(clearance, 0.05))
                rate = min(max(needed, comfortBrake), maxBrake)
            }
        }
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
            if !cars[i].inJunction && cars[i].reserved != cars[i].to && !reserve(i, cars[i].to) {
                // Never enter a junction we don't hold (the stop line should have caught this).
                cars[i].t = 1
                cars[i].speed = 0
            } else {
                let carry = (cars[i].t - 1) * cars[i].length
                if cars[i].inJunction {
                    release(i)
                    cars[i].from = cars[i].to
                    cars[i].to = cars[i].next
                    beginStraight(i)
                } else {
                    beginJunction(i)
                }
                cars[i].t = min(carry / max(cars[i].length, 0.1), 0.95)
            }
        }
        evaluate(i)
        cars[i].velocity = cars[i].forward * cars[i].speed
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

    // MARK: Junctions

    /// Takes one of `junction`'s slots if no current holder's path crosses ours.
    @discardableResult
    private func reserve(_ i: Int, _ junction: Int) -> Bool {
        if cars[i].reserved == junction { return true }
        let base = junction * 4
        var openSlot = -1
        for k in 0..<4 {
            let holder = Int(junctionSlots[base + k])
            if holder < 0 {
                if openSlot < 0 { openSlot = k }
                continue
            }
            if holder == i { continue }
            if conflicts[cars[i].movement * 16 + cars[holder].movement] { return false }
        }
        guard openSlot >= 0 else { return false }
        release(i)
        junctionSlots[base + openSlot] = Int16(i)
        cars[i].reserved = junction
        return true
    }

    private func release(_ i: Int) {
        let junction = cars[i].reserved
        guard junction >= 0 else { return }
        let base = junction * 4
        for k in 0..<4 where Int(junctionSlots[base + k]) == i {
            junctionSlots[base + k] = -1
        }
        cars[i].reserved = -1
    }

    // MARK: Impacts

    /// True if a moving car (the striker) will overlap AI car `i` within the next
    /// frame and a half, closing faster than `shuntSpeed`. Both boxes are moved
    /// forward along their velocities first, so cars merely passing close by
    /// (a parked car at the curb) never count.
    private func impactThreat(for i: Int, dt: Float) -> Bool {
        let mine = cars[i]
        let lookahead = dt * 1.5
        let myNext = mine.position + mine.velocity * lookahead
        for k in threats.indices where threats[k].traffic != i {
            let threat = threats[k]
            let strikerSpeed = simd_length(SIMD2<Float>(threat.velocity.x, threat.velocity.z))
            let relative = threat.velocity - mine.velocity
            let closing = simd_length(SIMD2<Float>(relative.x, relative.z))
            guard strikerSpeed > shuntSpeed, closing > shuntSpeed,
                  abs(threat.position.y - mine.position.y) < 2 else { continue }
            let theirNext = threat.position + threat.velocity * lookahead
            if CityLifeSystem.boxesOverlap(myNext, mine.forward, mine.halfWidth, mine.halfLength,
                                           theirNext, threat.forward, threat.halfWidth, threat.halfLength,
                                           margin: 0.05) {
                return true
            }
        }
        return false
    }

    /// Swaps in the dynamic body so physics resolves the hit: the car is shunted,
    /// spins and slides to a stop (yaw only, it never flips).
    private func knock(_ i: Int) {
        release(i)
        cars[i].mode = .knocked
        cars[i].knockedTime = 0
        cars[i].settledTime = 0
        cars[i].blockedTime = 0
        let body = CityLifeSystem.makeDynamicBody(dynamicShapes[i])
        carNodes[i].physicsBody = body
        let v = cars[i].velocity
        body.velocity = SCNVector3(x: v.x, y: 0, z: v.z)
    }

    private func updateKnocked(_ i: Int, dt: Float) {
        let presentation = carNodes[i].presentation
        cars[i].position = presentation.simdWorldPosition
        var forward = presentation.simdConvertVector(SIMD3<Float>(0, 0, 1), to: nil)
        forward.y = 0
        if simd_length_squared(forward) > 1e-6 { cars[i].forward = simd_normalize(forward) }
        if let v = carNodes[i].physicsBody?.velocity {
            cars[i].velocity = SIMD3<Float>(v.x, v.y, v.z)
        }
        let flat = simd_length(SIMD2<Float>(cars[i].velocity.x, cars[i].velocity.z))
        cars[i].speed = flat
        cars[i].knockedTime += dt
        cars[i].settledTime = flat < 0.6 ? cars[i].settledTime + dt : 0
    }

    private func restoreKinematic(_ i: Int) {
        guard cars[i].mode == .knocked else { return }
        carNodes[i].physicsBody = CityLifeSystem.makeKinematicBody(kinematicShapes[i])
        cars[i].mode = .driving
        cars[i].velocity = .zero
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
        // Decide now where to go at the far junction, so the car can slow for a turn
        // and reserve the right path.
        let next = roads.nextNode(after: cars[i].to, from: cars[i].from, using: &rng)
        cars[i].next = next
        let outgoing = simd_normalize(roads.position(of: next) - b)
        cars[i].upcomingTurn = simd_dot(direction, outgoing) <= 0.9
        cars[i].inDirection = RoadNetwork.directionIndex(direction)
        cars[i].outDirection = RoadNetwork.directionIndex(outgoing)
    }

    /// The curve through the junction at `to`, from our lane into the lane toward `next`.
    private func beginJunction(_ i: Int) {
        let center = roads.position(of: cars[i].to)
        let incoming = simd_normalize(center - roads.position(of: cars[i].from))
        let outgoing = simd_normalize(roads.position(of: cars[i].next) - center)
        let curve = CityLifeSystem.junctionCurve(center: center, incoming: incoming, outgoing: outgoing,
                                                 lane: roads.laneOffset, margin: intersectionMargin)
        cars[i].inJunction = true
        cars[i].p0 = curve.0
        cars[i].p1 = curve.1
        cars[i].p2 = curve.2
        cars[i].turning = simd_dot(incoming, outgoing) <= 0.9
        cars[i].turnSign = simd_cross(incoming, outgoing).y > 0 ? 1 : -1
        cars[i].length = max((simd_distance(curve.0, curve.2) + simd_distance(curve.0, curve.1)
                              + simd_distance(curve.1, curve.2)) * 0.5, 0.5)
        cars[i].t = 0
    }

    /// Control points of the quadratic Bézier through a junction.
    private static func junctionCurve(center: SIMD3<Float>, incoming: SIMD3<Float>, outgoing: SIMD3<Float>,
                                      lane: Float, margin: Float) -> (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>) {
        let laneIn = RoadNetwork.right(of: incoming) * lane
        let laneOut = RoadNetwork.right(of: outgoing) * lane
        let alignment = simd_dot(incoming, outgoing)
        let p0 = center - incoming * margin + laneIn
        let p2 = center + outgoing * margin + laneOut
        let p1: SIMD3<Float>
        if alignment > 0.9 {
            p1 = (p0 + p2) * 0.5
        } else if alignment < -0.9 {
            p1 = center + incoming * margin * 0.8          // dead-end U-turn
        } else {
            p1 = center + laneIn + laneOut                  // where the two lanes cross
        }
        return (p0, p1, p2)
    }

    private static func bezier(_ p0: SIMD3<Float>, _ p1: SIMD3<Float>, _ p2: SIMD3<Float>,
                               _ t: Float) -> SIMD3<Float> {
        let u = 1 - t
        return u * u * p0 + 2 * u * t * p1 + t * t * p2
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
        restoreKinematic(i)
        release(i)
        candidates: for attempt in 0..<24 {
            let from = Int.random(in: 0..<roads.nodeCount, using: &rng)
            let to = roads.neighbor(of: from, Int.random(in: 0..<4, using: &rng))
            guard to >= 0 else { continue }
            cars[i].from = from
            cars[i].to = to
            beginStraight(i)
            // Stay short of the far stop line so a fresh car never appears on a zebra.
            cars[i].t = Float.random(in: 0.05 ... 0.6, using: &rng)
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
            cars[i].mode = .driving
            if cars[i].driverDead {
                cars[i].driverDead = false
                cars[i].cruise = cars[i].normalCruise
            }
            cars[i].speed = cars[i].cruise * 0.6
            cars[i].velocity = cars[i].forward * cars[i].speed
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
        restoreKinematic(i)
        release(i)
        cars[i].active = false
        cars[i].speed = 0
        cars[i].velocity = .zero
        cars[i].position = SIMD3<Float>(0, -200, 0)
        carNodes[i].isHidden = true
        carNodes[i].simdPosition = cars[i].position
        carNodes[i].simdOrientation = simd_quatf(angle: 0, axis: SIMD3<Float>(0, 1, 0))
    }

    // MARK: - Pedestrians (after physics and the camera)

    func updatePedestrians(deltaTime dt: Float, focus: SIMD3<Float>, cameraForward: SIMD3<Float>,
                           vehicles: VehicleSystem, frustum: ViewFrustum?) {
        guard dt > 0, populated else { return }
        gatherThreats(vehicles: vehicles, includeDrivingTraffic: true)
        var spawnedThisFrame = false
        var culled = 0
        lifeTime += dt
        for i in 0..<CityLifeSystem.pedestrianPoolSize {
            if !pedestrians[i].active {
                if i < budget.pedestrians, !spawnedThisFrame {
                    spawnedThisFrame = true
                    _ = spawnPedestrian(i, focus: focus, cameraForward: cameraForward,
                                        distance: pedestrianRespawnDistance, preferHidden: true)
                }
                continue
            }

            pedestrians[i].crossCooldown -= dt
            let moving = stepPedestrian(i, dt: dt, focus: focus)
            let mode = pedestrians[i].mode
            if mode != .knocked && mode != .recovering && !pedestrians[i].dead {
                _ = reactToThreats(i, vehicles: vehicles)
            }

            let position = pedestrians[i].position
            pedestrians[i].onRoad = !roads.isOnBlock(SIMD2<Float>(position.x, position.z))
            let distance = simd_distance(position, focus)
            let expired = pedestrians[i].dead && pedestrians[i].timer > 45 && distance > 25
            if distance > pedestrianDespawnRadius || expired {
                if !spawnPedestrian(i, focus: focus, cameraForward: cameraForward,
                                    distance: pedestrianRespawnDistance, preferHidden: true) {
                    parkPedestrian(i)
                }
                continue
            }

            // Hidden when far away or outside the view (close ones stay for their shadows).
            let inFrustum = frustum?.intersects(center: position + SIMD3<Float>(0, 0.9, 0), radius: 1.3) ?? true
            let inRange = distance < pedestrianVisibleRadius
            if inRange && !inFrustum && distance > 14 { culled += 1 }
            let visible = inRange && (inFrustum || distance <= 14)
            if visible != pedestrians[i].visible {
                pedestrians[i].visible = visible
                pedestrianRoots[i].isHidden = !visible
            }
            let root = pedestrianRoots[i]
            guard visible else {
                // Keep the collider where the person is even while not drawn.
                root.simdPosition = position
                continue
            }

            var bob: Float = 0
            if let rig = pedestrianRigs[i], inFrustum || distance <= 14 {
                // Skinned characters animate everywhere they're drawn (16 joints: cheap).
                let wounded = pedestrians[i].wounded
                let running = mode == .evading || (mode == .fleeing && !wounded)
                let pace: Float = mode == .evading ? 3 : (mode == .fleeing ? (wounded ? 1.2 : 2.6)
                                                          : (mode == .fighting ? 1.4 : 1))
                if moving {
                    pedestrians[i].phase = (pedestrians[i].phase + pedestrians[i].speed * dt * 5.2 * pace)
                        .truncatingRemainder(dividingBy: 2 * Float.pi)
                }
                let lying = pedestrians[i].tumble > 0.05
                let stride: Float = moving && !lying ? (running ? 1.55 : 0.75 + 0.2 * pedestrians[i].speed) : 0
                rig.phone = mode == .calling
                switch mode {
                case .surrendering: rig.gesture = pedestrians[i].cowers ? .cower : .handsUp
                case .fighting: rig.gesture = .guardUp
                default: rig.gesture = wounded && !lying ? .holdSide : .none
                }
                let punchTime = pedestrians[i].punchTime
                rig.punch = mode == .fighting && punchTime >= 0 ? sin(min(punchTime / 0.42, 1) * Float.pi) : 0
                rig.stagger = mode == .staggering ? min(pedestrians[i].staggerTime * 3, 1) * min(pedestrians[i].timer * 2.5, 1) : 0
                rig.pose(phase: pedestrians[i].phase, amount: wounded && moving && !lying ? min(stride, 0.6) : stride,
                         time: lifeTime + Float(i) * 0.7)
                bob = stride > 0 ? abs(cos(pedestrians[i].phase)) * 0.022 * min(stride, 1.3) : 0
            } else if pedestrianRigs[i] == nil, distance < pedestrianAnimateRadius && inFrustum {
                if moving {
                    let pace: Float = mode == .evading ? 3 : 1
                    pedestrians[i].phase = (pedestrians[i].phase + pedestrians[i].speed * dt * 5.2 * pace)
                        .truncatingRemainder(dividingBy: 2 * Float.pi)
                }
                let lying = pedestrians[i].tumble > 0.05
                let swing: Float = moving && !lying ? sin(pedestrians[i].phase) * 0.45 : (lying ? 0.25 : 0)
                bob = moving && !lying ? abs(cos(pedestrians[i].phase)) * 0.03 : 0
                pedestrianLeftLegs[i].simdOrientation = simd_quatf(angle: swing, axis: SIMD3<Float>(1, 0, 0))
                pedestrianRightLegs[i].simdOrientation = simd_quatf(angle: -swing, axis: SIMD3<Float>(1, 0, 0))
            }
            let tumble = pedestrians[i].tumble
            // Lying down the blob would tilt up with the body: hide it.
            let down = tumble > 0.05
            if pedestrianBlobs.indices.contains(i), pedestrianBlobs[i].isHidden != down { pedestrianBlobs[i].isHidden = down }
            root.simdPosition = position + SIMD3<Float>(0, bob + 0.2 * sin(tumble), 0)
            let yaw = simd_quatf(angle: pedestrians[i].yaw, axis: SIMD3<Float>(0, 1, 0))
            if tumble > 0.001 {
                root.simdOrientation = simd_quatf(angle: tumble, axis: pedestrians[i].tumbleAxis) * yaw
            } else {
                root.simdOrientation = yaw
            }
        }
        culledPedestrians = culled
    }

    /// Advances pedestrian `i` by its mode. Returns true if its legs should be walking.
    private func stepPedestrian(_ i: Int, dt: Float, focus: SIMD3<Float>) -> Bool {
        switch pedestrians[i].mode {
        case .walking:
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
            let segment = loopSegment(i)
            if segment != pedestrians[i].lastSegment {
                let previous = pedestrians[i].lastSegment
                pedestrians[i].lastSegment = segment
                if previous >= 0, pedestrians[i].crossCooldown <= 0,
                   Float.random(in: 0 ... 1, using: &rng) < crossingChance {
                    let corner = pedestrians[i].direction > 0 ? segment : (segment + 1) % 4
                    if beginWaitingToCross(i, corner: corner) { return false }
                }
            }
            let (position, facing) = loopPosition(i)
            pedestrians[i].position = position
            turn(i, toward: facing, dt: dt)

            // Wait for the player if they're right in front.
            let toPlayer = focus - position
            let ahead = simd_dot(toPlayer, facing)
            if moving, ahead > 0, ahead < 1.8, abs(simd_dot(toPlayer, RoadNetwork.right(of: facing))) < 0.8 {
                pedestrians[i].pause = max(pedestrians[i].pause, 0.6)
            }
            return moving

        case .waitingToCross:
            pedestrians[i].timer += dt
            pedestrians[i].position = pedestrians[i].crossStart
            turn(i, toward: simd_normalize(pedestrians[i].crossEnd - pedestrians[i].crossStart), dt: dt)
            if crossingIsClear(i) {
                pedestrians[i].mode = .crossing
                pedestrians[i].crossProgress = 0
                let slot = pedestrians[i].crossJunction * 4 + pedestrians[i].crossArm
                crosswalkCounts[slot] = crosswalkCounts[slot] &+ 1
            } else if pedestrians[i].timer > 9 {
                // Give up and keep walking round the block.
                pedestrians[i].mode = .walking
                pedestrians[i].crossCooldown = 12
            }
            return false

        case .crossing:
            pedestrians[i].crossProgress += crossingSpeed * dt
            let t = min(pedestrians[i].crossProgress / pedestrians[i].crossLength, 1)
            var position = simd_mix(pedestrians[i].crossStart, pedestrians[i].crossEnd, SIMD3<Float>(repeating: t))
            position.y = roads.groundHeight(at: SIMD2<Float>(position.x, position.z))
            pedestrians[i].position = position
            turn(i, toward: simd_normalize(pedestrians[i].crossEnd - pedestrians[i].crossStart), dt: dt)
            if t >= 1 {
                endCrossing(i)
                pedestrians[i].block = pedestrians[i].crossTargetBlock
                pedestrians[i].s = pedestrians[i].crossTargetS
                pedestrians[i].lastSegment = loopSegment(i)
                pedestrians[i].crossCooldown = 20
                pedestrians[i].mode = .walking
            }
            return true

        case .evading:
            pedestrians[i].timer -= dt
            var position = pedestrians[i].position + pedestrians[i].velocity * dt
            pedestrians[i].velocity *= exp(-3.5 * dt)
            position = keepOutOfBuildings(position)
            position.y = roads.groundHeight(at: SIMD2<Float>(position.x, position.z))
            pedestrians[i].position = position
            if pedestrians[i].timer <= 0 {
                pedestrians[i].mode = .stunned
                pedestrians[i].timer = 1.1
            }
            return true

        case .stunned:
            pedestrians[i].timer -= dt
            if pedestrians[i].timer <= 0 { beginReturn(i) }
            return false

        case .knocked:
            pedestrians[i].timer += dt
            pedestrians[i].velocity.y -= 9.81 * dt
            var position = pedestrians[i].position + pedestrians[i].velocity * dt
            position = keepOutOfBuildings(position)
            let ground = roads.groundHeight(at: SIMD2<Float>(position.x, position.z))
            pedestrians[i].tumble = min(pedestrians[i].tumble + dt * 7, Float.pi / 2)
            var landed = false
            if position.y <= ground {
                position.y = ground
                landed = true
                if pedestrians[i].velocity.y < 0 {
                    pedestrians[i].velocity.y = pedestrians[i].velocity.y < -2.5 ? -pedestrians[i].velocity.y * 0.2 : 0
                }
                // Sliding friction on the ground.
                let horizontal = SIMD2<Float>(pedestrians[i].velocity.x, pedestrians[i].velocity.z)
                let speed = simd_length(horizontal)
                if speed > 1e-3 {
                    let scale = max(speed - 7 * dt, 0) / speed
                    pedestrians[i].velocity.x *= scale
                    pedestrians[i].velocity.z *= scale
                }
            }
            pedestrians[i].position = position
            let sliding = simd_length(SIMD2<Float>(pedestrians[i].velocity.x, pedestrians[i].velocity.z))
            if landed && pedestrians[i].timer > 2.8 && sliding < 0.2 && !pedestrians[i].dead {
                pedestrians[i].mode = .recovering
                pedestrians[i].velocity = .zero
            }
            return false

        case .recovering:
            pedestrians[i].tumble -= dt * (Float.pi / 2) / 0.9
            if pedestrians[i].tumble <= 0 {
                pedestrians[i].tumble = 0
                if pedestrians[i].panic > 0 {
                    startFlee(i, from: pedestrians[i].fleeFrom, duration: pedestrians[i].panic)
                } else {
                    beginReturn(i)
                }
            }
            return false

        case .returning:
            let toTarget = pedestrians[i].target - pedestrians[i].position
            let flat = SIMD3<Float>(toTarget.x, 0, toTarget.z)
            let distance = simd_length(flat)
            if distance < 0.15 {
                pedestrians[i].mode = .walking
                pedestrians[i].s = pedestrians[i].targetS
                pedestrians[i].lastSegment = loopSegment(i)
                return false
            }
            let direction = flat / distance
            var position = pedestrians[i].position + direction * min(1.6 * dt, distance)
            position.y = roads.groundHeight(at: SIMD2<Float>(position.x, position.z))
            pedestrians[i].position = position
            turn(i, toward: direction, dt: dt)
            return true

        case .calling:
            // On the phone, glancing about; gives up after a while.
            pedestrians[i].timer -= dt
            turn(i, toward: simd_normalize(SIMD3<Float>(sin(pedestrians[i].timer * 0.6), 0, cos(pedestrians[i].timer * 0.6))), dt: dt * 0.2)
            if pedestrians[i].timer <= 0 { startFlee(i, from: pedestrians[i].fleeFrom, duration: 6) }
            return false

        case .surrendering:
            // Facing the gun; the timer is topped up while it's still on them.
            pedestrians[i].timer -= dt
            let toGun = pedestrians[i].fleeFrom - pedestrians[i].position
            turn(i, toward: simd_normalize(SIMD3<Float>(toGun.x, 0, toGun.z) + SIMD3<Float>(0.0001, 0, 0)), dt: dt)
            if pedestrians[i].timer <= 0 {
                startFlee(i, from: pedestrians[i].fleeFrom, duration: Float.random(in: 8 ... 13, using: &rng))
            }
            return false

        case .staggering:
            pedestrians[i].timer -= dt
            pedestrians[i].staggerTime += dt
            var position = pedestrians[i].position + pedestrians[i].velocity * dt
            pedestrians[i].velocity *= exp(-5 * dt)
            position = keepOutOfBuildings(position)
            position.y = roads.groundHeight(at: SIMD2<Float>(position.x, position.z))
            pedestrians[i].position = position
            if pedestrians[i].timer <= 0 {
                pedestrians[i].velocity = .zero
                if pedestrians[i].wounded {
                    pedestrians[i].mode = .wounded
                    pedestrians[i].timer = Float.random(in: 12 ... 18, using: &rng)
                } else if pedestrians[i].fighter, playerOnFoot != nil {
                    pedestrians[i].mode = .fighting
                    pedestrians[i].timer = Float.random(in: 10 ... 16, using: &rng)
                    pedestrians[i].attackTimer = Float.random(in: 0.35 ... 0.7, using: &rng)
                    pedestrians[i].punchTime = -1
                } else {
                    startFlee(i, from: pedestrians[i].fleeFrom, duration: Float.random(in: 7 ... 11, using: &rng))
                }
            }
            return true

        case .wounded:
            // Limping away from whoever did it, a hand on the wound.
            pedestrians[i].timer -= dt
            var away = pedestrians[i].position - pedestrians[i].fleeFrom
            away.y = 0
            let length = simd_length(away)
            away = length > 0.1 ? away / length : SIMD3<Float>(sin(pedestrians[i].yaw), 0, cos(pedestrians[i].yaw))
            var position = pedestrians[i].position + away * 1.0 * dt
            position = keepOutOfBuildings(position)
            position.y = roads.groundHeight(at: SIMD2<Float>(position.x, position.z))
            pedestrians[i].position = position
            turn(i, toward: away, dt: dt * 0.6)
            if pedestrians[i].timer <= 0 { beginReturn(i) }
            return true

        case .fighting:
            pedestrians[i].timer -= dt
            guard let player = playerOnFoot else {
                startFlee(i, from: pedestrians[i].fleeFrom, duration: 6)
                return true
            }
            pedestrians[i].fleeFrom = player
            var toPlayer = player - pedestrians[i].position
            toPlayer.y = 0
            let distance = simd_length(toPlayer)
            let facing = distance > 0.05 ? toPlayer / distance : SIMD3<Float>(sin(pedestrians[i].yaw), 0, cos(pedestrians[i].yaw))
            turn(i, toward: facing, dt: dt)
            if pedestrians[i].timer <= 0 || distance > 14 {
                pedestrians[i].punchTime = -1
                startFlee(i, from: player, duration: 6)
                return true
            }
            if pedestrians[i].punchTime >= 0 {
                pedestrians[i].punchTime += dt
                if !pedestrians[i].punchLanded && pedestrians[i].punchTime > 0.21 {
                    pedestrians[i].punchLanded = true
                    if distance < 1.4 { onPunchPlayer?(pedestrians[i].position) }
                }
                if pedestrians[i].punchTime > 0.42 { pedestrians[i].punchTime = -1 }
                return false
            }
            // Close in to arm's length (circling a little), back off if crowded.
            var step = SIMD3<Float>(repeating: 0)
            if distance > 1.15 {
                step = facing * min(2.3 * dt, distance - 1.0)
            } else if distance < 0.75 {
                step = -facing * 1.2 * dt
            } else {
                step = RoadNetwork.right(of: facing) * sin(lifeTime * 0.9 + Float(i)) * 0.5 * dt
            }
            var position = keepOutOfBuildings(pedestrians[i].position + step)
            position.y = roads.groundHeight(at: SIMD2<Float>(position.x, position.z))
            pedestrians[i].position = position
            pedestrians[i].attackTimer -= dt
            if pedestrians[i].attackTimer <= 0, distance < 1.35 {
                pedestrians[i].punchTime = 0
                pedestrians[i].punchLanded = false
                pedestrians[i].attackTimer = Float.random(in: 0.9 ... 1.6, using: &rng)
            }
            return simd_length(step) > 0.3 * dt

        case .fleeing:
            pedestrians[i].timer -= dt
            var away = pedestrians[i].position - pedestrians[i].fleeFrom
            away.y = 0
            let length = simd_length(away)
            away = length > 0.1 ? away / length : SIMD3<Float>(sin(pedestrians[i].yaw), 0, cos(pedestrians[i].yaw))
            // A little weave so a crowd doesn't run in lockstep.
            let weave = sin(pedestrians[i].timer * 1.7 + Float(i)) * 0.35
            let direction = simd_normalize(away + RoadNetwork.right(of: away) * weave)
            var position = pedestrians[i].position + direction * (pedestrians[i].wounded ? 1.4 : 4.6) * dt
            position = keepOutOfBuildings(position)
            position.y = roads.groundHeight(at: SIMD2<Float>(position.x, position.z))
            pedestrians[i].position = position
            turn(i, toward: direction, dt: dt)
            if pedestrians[i].timer <= 0 {
                pedestrians[i].panic = 0
                beginReturn(i)
            }
            return true
        }
    }

    private func turn(_ i: Int, toward facing: SIMD3<Float>, dt: Float) {
        guard simd_length_squared(facing) > 1e-6 else { return }
        let targetYaw = atan2(facing.x, facing.z)
        pedestrians[i].yaw += shortestAngle(from: pedestrians[i].yaw, to: targetYaw) * smoothingFactor(10, dt)
    }

    // MARK: Pedestrian reactions

    /// Contact with a car → knockdown (fast) or nudge (slow); a car on a collision
    /// course → evasive sidestep. Returns true if the pedestrian reacted.
    private func reactToThreats(_ i: Int, vehicles: VehicleSystem) -> Bool {
        let position = pedestrians[i].position
        let canEvade = pedestrians[i].mode != .evading
        for k in threats.indices {
            let threat = threats[k]
            let relative = position - threat.position
            guard abs(relative.y) < 2.2 else { continue }
            let flat = SIMD3<Float>(relative.x, 0, relative.z)
            guard simd_length_squared(flat) < 900 else { continue }
            let velocity = SIMD3<Float>(threat.velocity.x, 0, threat.velocity.z)
            let speed = simd_length(velocity)
            let right = RoadNetwork.right(of: threat.forward)
            let lateral = simd_dot(flat, right)
            let along = simd_dot(flat, threat.forward)
            let dx = max(abs(lateral) - threat.halfWidth, 0)
            let dz = max(abs(along) - threat.halfLength, 0)

            let lateralSign: Float = lateral >= 0 ? 1 : -1
            if dx * dx + dz * dz < pedestrianRadius * pedestrianRadius {
                if speed > knockdownSpeed {
                    knockDown(i, threat: threat, velocity: velocity, speed: speed, vehicles: vehicles)
                } else {
                    // Slow contact: step out of the car's way, then stop.
                    let alongSign: Float = along >= 0 ? 1 : -1
                    let sideways = abs(lateral) - threat.halfWidth > abs(along) - threat.halfLength
                    let away: SIMD3<Float> = sideways ? right * lateralSign : threat.forward * alongSign
                    startEvade(i, velocity: away * 2.2, duration: 0.35)
                }
                return true
            }

            guard canEvade, speed > 3 else { continue }
            let time = simd_dot(flat, velocity) / (speed * speed)
            guard time > 0.12, time < 1.3 else { continue }
            let miss = flat - velocity * time
            let missDistance = simd_length(miss)
            guard missDistance < threat.halfWidth + 1.0 else { continue }
            let away: SIMD3<Float> = missDistance > 0.05 ? miss / missDistance : right * lateralSign
            startEvade(i, velocity: away * 4.6, duration: 0.5)
            return true
        }
        return false
    }

    private func startEvade(_ i: Int, velocity: SIMD3<Float>, duration: Float) {
        endCrossing(i)
        pedestrians[i].mode = .evading
        pedestrians[i].velocity = velocity
        pedestrians[i].timer = duration
        pedestrians[i].pause = 0
    }

    private func knockDown(_ i: Int, threat: Threat, velocity: SIMD3<Float>, speed: Float, vehicles: VehicleSystem) {
        endCrossing(i)
        let direction = velocity / speed
        var side = pedestrians[i].position - threat.position
        side -= direction * simd_dot(side, direction)
        side.y = 0
        let sideLength = simd_length(side)
        let lateral = sideLength > 0.05 ? side / sideLength * 1.2 : .zero
        pedestrians[i].velocity = direction * min(speed * 0.9, 14) + lateral
            + SIMD3<Float>(0, min(1.8 + speed * 0.12, 4.5), 0)
        pedestrians[i].tumbleAxis = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), direction))
        pedestrians[i].mode = .knocked
        pedestrians[i].timer = 0
        pedestrians[i].pause = 0
        // The car feels it too (small: a person is ~5 % of a car's mass).
        if threat.vehicle >= 0, threat.vehicle < vehicles.vehicles.count {
            vehicles.vehicles[threat.vehicle].applyImpulse(-direction * 40 * min(speed, 12))
        }
    }

    /// After evading or getting up: walk back to the nearest point of the nearest block loop.
    private func beginReturn(_ i: Int) {
        let position = pedestrians[i].position
        pedestrians[i].block = roads.nearestBlock(to: SIMD2<Float>(position.x, position.z))
        let (point, s) = nearestLoopPoint(i, to: position)
        pedestrians[i].target = point
        pedestrians[i].targetS = s
        pedestrians[i].mode = .returning
    }

    /// Thrown pedestrians land on the sidewalk in front of a building, never inside it.
    private func keepOutOfBuildings(_ p: SIMD3<Float>) -> SIMD3<Float> {
        let (bx, bz) = roads.blockCoordinates(near: SIMD2<Float>(p.x, p.z))
        guard roads.blockIndex(bx, bz) >= 0 else { return p }
        let center = SIMD2<Float>(Float(bx), Float(bz)) * roads.blockPitch
        let inner = roads.sidewalkPath - 0.5
        var local = SIMD2<Float>(p.x, p.z) - center
        guard abs(local.x) < inner, abs(local.y) < inner else { return p }
        if abs(local.x) > abs(local.y) {
            local.x = local.x >= 0 ? inner : -inner
        } else {
            local.y = local.y >= 0 ? inner : -inner
        }
        return SIMD3<Float>(center.x + local.x, p.y, center.y + local.y)
    }

    // MARK: Crossing the road

    /// At loop corner `corner` (0 … 3, see `loopPoint`), picks a zebra to a
    /// neighbouring block and starts waiting at the curb.
    private func beginWaitingToCross(_ i: Int, corner: Int) -> Bool {
        let signs: [(Float, Float)] = [(-1, -1), (1, -1), (1, 1), (-1, 1)]
        let (sx, sz) = signs[corner]
        let perSide = roads.blocksPerSide
        let bx = pedestrians[i].block / perSide - roads.blockGridRadius
        let bz = pedestrians[i].block % perSide - roads.blockGridRadius
        let alongX = roads.blockIndex(bx + Int(sx), bz) >= 0
        let alongZ = roads.blockIndex(bx, bz + Int(sz)) >= 0
        guard alongX || alongZ else { return false }
        let crossX = alongX && (!alongZ || Bool.random(using: &rng))

        let half = loopHalf(i)
        let pitch = roads.blockPitch
        let center = roads.blockCenters[pedestrians[i].block]
        let y = roads.curbHeight
        let start = SIMD3<Float>(center.x + sx * half, y, center.y + sz * half)
        let end: SIMD3<Float>
        let targetBlock: Int
        let targetCorner: (Float, Float)
        let junctionPoint = SIMD2<Float>(center.x + sx * pitch / 2, center.y + sz * pitch / 2)
        let arm: Int
        if crossX {
            end = SIMD3<Float>(center.x + sx * (pitch - half), y, center.y + sz * half)
            targetBlock = roads.blockIndex(bx + Int(sx), bz)
            targetCorner = (-sx, sz)
            arm = sz > 0 ? 3 : 2          // zebra lies on the arm toward our block row
        } else {
            end = SIMD3<Float>(center.x + sx * half, y, center.y + sz * (pitch - half))
            targetBlock = roads.blockIndex(bx, bz + Int(sz))
            targetCorner = (sx, -sz)
            arm = sx > 0 ? 1 : 0
        }
        let junction = roads.node(at: junctionPoint)
        guard junction >= 0, targetBlock >= 0 else { return false }

        pedestrians[i].s = cornerParameter(i, sx: sx, sz: sz)
        pedestrians[i].crossStart = start
        pedestrians[i].crossEnd = end
        pedestrians[i].crossLength = max(simd_distance(start, end), 0.5)
        pedestrians[i].crossJunction = junction
        pedestrians[i].crossArm = arm
        pedestrians[i].crossTargetBlock = targetBlock
        pedestrians[i].crossTargetS = cornerParameter(i, sx: targetCorner.0, sz: targetCorner.1)
        pedestrians[i].mode = .waitingToCross
        pedestrians[i].timer = 0
        pedestrians[i].pause = 0
        return true
    }

    /// No car on, about to reach, or (holding the junction and) about to turn across this zebra.
    private func crossingIsClear(_ i: Int) -> Bool {
        let start = pedestrians[i].crossStart, end = pedestrians[i].crossEnd
        let axis = simd_normalize(end - start)
        let middle = (start + end) * 0.5
        let halfSpan = pedestrians[i].crossLength / 2
        let junction = pedestrians[i].crossJunction

        func blocks(position: SIMD3<Float>, forward: SIMD3<Float>, speed: Float, halfLength: Float,
                    minimumSpeed: Float) -> Bool {
            let relative = position - middle
            // On or right next to the crossing.
            let alongCrossing = simd_dot(relative, axis)
            let offCrossing = simd_length(relative - axis * alongCrossing)
            if abs(alongCrossing) < halfSpan + 1, offCrossing < halfLength + 1.6 { return true }
            // Heading for it soon.
            guard speed > minimumSpeed else { return false }
            let distance = simd_dot(middle - position, forward)
            guard distance > -halfLength else { return false }
            let hit = position + forward * distance
            guard abs(simd_dot(hit - middle, axis)) < halfSpan + 1.5 else { return false }
            return (distance - halfLength) / speed < 4
        }

        for j in 0..<CityLifeSystem.trafficPoolSize where cars[j].active {
            if cars[j].mode == .driving, cars[j].reserved == junction,
               cars[j].outDirection == pedestrians[i].crossArm { return false }
            if blocks(position: cars[j].position, forward: cars[j].forward, speed: cars[j].speed,
                      halfLength: cars[j].halfLength, minimumSpeed: 0.5) { return false }
        }
        for k in threats.indices where threats[k].vehicle >= 0 {
            let threat = threats[k]
            let speed = simd_length(SIMD2<Float>(threat.velocity.x, threat.velocity.z))
            if blocks(position: threat.position, forward: threat.forward, speed: speed,
                      halfLength: threat.halfLength, minimumSpeed: 1) { return false }
        }
        return true
    }

    /// Leaves the zebra count (aborted, knocked down or finished).
    private func endCrossing(_ i: Int) {
        guard pedestrians[i].mode == .crossing, pedestrians[i].crossJunction >= 0 else { return }
        let slot = pedestrians[i].crossJunction * 4 + pedestrians[i].crossArm
        if crosswalkCounts[slot] > 0 { crosswalkCounts[slot] -= 1 }
        pedestrians[i].crossJunction = -1
    }

    // MARK: Loop geometry

    /// Half-size of pedestrian `i`'s loop: each walking direction keeps to its own lane.
    private func loopHalf(_ i: Int) -> Float {
        roads.sidewalkPath + (pedestrians[i].direction > 0 ? 0.3 : -0.3)
    }

    private func loopSegment(_ i: Int) -> Int {
        let side = 2 * loopHalf(i)
        var u = pedestrians[i].s.truncatingRemainder(dividingBy: 4 * side)
        if u < 0 { u += 4 * side }
        return min(Int(u / side), 3)
    }

    /// World position on pedestrian `i`'s loop and its direction of travel there.
    private func loopPosition(_ i: Int) -> (SIMD3<Float>, SIMD3<Float>) {
        let (local, along) = loopPoint(i)
        let center = roads.blockCenters[pedestrians[i].block]
        let facing = SIMD3<Float>(along.x, 0, along.y) * pedestrians[i].direction
        return (SIMD3<Float>(center.x + local.x, roads.curbHeight, center.y + local.y), facing)
    }

    /// Position on pedestrian `i`'s block loop (relative to the block centre) and the
    /// loop's direction of increasing `s` there. Corners: 0 (-h,-h), 1 (h,-h), 2 (h,h), 3 (-h,h).
    private func loopPoint(_ i: Int) -> (SIMD2<Float>, SIMD2<Float>) {
        let half = loopHalf(i)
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

    /// Loop parameter of the corner with signs (sx, sz).
    private func cornerParameter(_ i: Int, sx: Float, sz: Float) -> Float {
        let side = 2 * loopHalf(i)
        switch (sx > 0, sz > 0) {
        case (false, false): return 0
        case (true, false): return side
        case (true, true): return 2 * side
        case (false, true): return 3 * side
        }
    }

    /// Closest point on pedestrian `i`'s current block loop to `p`, and its loop parameter.
    private func nearestLoopPoint(_ i: Int, to p: SIMD3<Float>) -> (SIMD3<Float>, Float) {
        let half = loopHalf(i)
        let side = 2 * half
        let center = roads.blockCenters[pedestrians[i].block]
        var local = SIMD2<Float>(min(max(p.x - center.x, -half), half), min(max(p.z - center.y, -half), half))
        // Inside the loop: push out to the nearest edge.
        if abs(local.x) < half && abs(local.y) < half {
            if half - abs(local.x) < half - abs(local.y) {
                local.x = local.x >= 0 ? half : -half
            } else {
                local.y = local.y >= 0 ? half : -half
            }
        }
        let s: Float
        if abs(local.y + half) < 1e-3 {
            s = local.x + half                                // segment 0: (a, -h)
        } else if abs(local.x - half) < 1e-3 {
            s = side + local.y + half                         // segment 1: (h, a)
        } else if abs(local.y - half) < 1e-3 {
            s = 2 * side + (-local.x) + half                  // segment 2: (-a, h)
        } else {
            s = 3 * side + (-local.y) + half                  // segment 3: (-h, -a)
        }
        return (SIMD3<Float>(center.x + local.x, roads.curbHeight, center.y + local.y), s)
    }

    private func spawnPedestrian(_ i: Int, focus: SIMD3<Float>, cameraForward: SIMD3<Float>,
                                 distance: ClosedRange<Float>, preferHidden: Bool) -> Bool {
        guard !roads.blockCenters.isEmpty else { return false }
        endCrossing(i)
        for attempt in 0..<16 {
            pedestrians[i].block = Int.random(in: 0..<roads.blockCenters.count, using: &rng)
            pedestrians[i].direction = Bool.random(using: &rng) ? 1 : -1
            pedestrians[i].s = Float.random(in: 0 ..< (8 * roads.sidewalkPath), using: &rng)
            let (position, facing) = loopPosition(i)
            let offset = position - focus
            let d = simd_length(offset)
            guard distance.contains(d) else { continue }
            if preferHidden && attempt < 12 && simd_dot(offset / max(d, 0.01), cameraForward) > 0.4 { continue }

            pedestrians[i].active = true
            pedestrians[i].mode = .walking
            pedestrians[i].position = position
            pedestrians[i].pause = 0
            pedestrians[i].tumble = 0
            pedestrians[i].dead = false
            pedestrians[i].panic = 0
            pedestrians[i].health = 100
            pedestrians[i].wounded = false
            pedestrians[i].fighter = Float.random(in: 0 ... 1, using: &rng) < 0.4
            pedestrians[i].cowers = Float.random(in: 0 ... 1, using: &rng) < 0.3
            pedestrians[i].punchTime = -1
            setPedestrianSolid(i, true)
            pedestrians[i].velocity = .zero
            pedestrians[i].onRoad = false
            pedestrians[i].lastSegment = loopSegment(i)
            pedestrians[i].yaw = atan2(facing.x, facing.z)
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
        endCrossing(i)
        pedestrians[i].active = false
        pedestrians[i].visible = false
        pedestrians[i].onRoad = false
        pedestrians[i].mode = .walking
        pedestrians[i].tumble = 0
        pedestrianRoots[i].isHidden = true
        pedestrianRoots[i].simdPosition = SIMD3<Float>(0, -200, 0)
    }

    // MARK: - Shared

    /// Moving vehicles this frame: the drivable cars, knocked traffic, and (for
    /// pedestrians) traffic that is still driving.
    private func gatherThreats(vehicles: VehicleSystem, includeDrivingTraffic: Bool) {
        threats.removeAll(keepingCapacity: true)
        for (k, vehicle) in vehicles.vehicles.enumerated() where vehicle.node.parent != nil {
            let size = vehicle.spec.bodySize
            threats.append(Threat(position: vehicle.worldPosition, forward: vehicle.forwardDirection,
                                  velocity: vehicle.velocity, halfWidth: size.x / 2, halfLength: size.z / 2,
                                  vehicle: k, traffic: -1))
        }
        for j in 0..<CityLifeSystem.trafficPoolSize where cars[j].active {
            guard includeDrivingTraffic || cars[j].mode == .knocked else { continue }
            threats.append(Threat(position: cars[j].position, forward: cars[j].forward, velocity: cars[j].velocity,
                                  halfWidth: cars[j].halfWidth, halfLength: cars[j].halfLength,
                                  vehicle: -1, traffic: j))
        }
    }

    /// Separating-axis test for two oriented boxes on the ground plane.
    private static func boxesOverlap(_ a: SIMD3<Float>, _ forwardA: SIMD3<Float>, _ halfWidthA: Float,
                                     _ halfLengthA: Float, _ b: SIMD3<Float>, _ forwardB: SIMD3<Float>,
                                     _ halfWidthB: Float, _ halfLengthB: Float, margin: Float) -> Bool {
        let rightA = RoadNetwork.right(of: forwardA), rightB = RoadNetwork.right(of: forwardB)
        let delta = SIMD3<Float>(b.x - a.x, 0, b.z - a.z)
        func separated(_ axis: SIMD3<Float>) -> Bool {
            let ra = halfWidthA * abs(simd_dot(rightA, axis)) + halfLengthA * abs(simd_dot(forwardA, axis))
            let rb = halfWidthB * abs(simd_dot(rightB, axis)) + halfLengthB * abs(simd_dot(forwardB, axis))
            return abs(simd_dot(delta, axis)) > ra + rb + margin
        }
        return !(separated(forwardA) || separated(rightA) || separated(forwardB) || separated(rightB))
    }

    /// Which pairs of junction movements (incoming × 4 + outgoing direction) come
    /// within 2.6 m of each other along their real Bézier curves.
    private static func buildConflictTable(lane: Float, margin: Float) -> [Bool] {
        var table = [Bool](repeating: false, count: 256)
        var paths: [[SIMD3<Float>]] = []
        for movement in 0..<16 {
            let incoming = RoadNetwork.direction(movement / 4)
            let outgoing = RoadNetwork.direction(movement % 4)
            let curve = junctionCurve(center: .zero, incoming: incoming, outgoing: outgoing, lane: lane, margin: margin)
            var points: [SIMD3<Float>] = []
            for k in 0...24 { points.append(bezier(curve.0, curve.1, curve.2, Float(k) / 24)) }
            paths.append(points)
        }
        for a in 0..<16 {
            for b in 0..<16 where a / 4 != b / 4 {     // same approach = one queue
                var closest = Float.greatestFiniteMagnitude
                for p in paths[a] {
                    for q in paths[b] { closest = min(closest, simd_distance(p, q)) }
                }
                table[a * 16 + b] = closest < 2.6
            }
        }
        return table
    }

    #if DEBUG
    /// Checks that every lane and junction curve keeps a 2.0 × 4.9 m car off the
    /// curbs (block slabs). Prints anything that doesn't.
    private func auditLanes() {
        var problems = 0
        for node in 0..<roads.nodeCount {
            for inIndex in 0..<4 {
                let from = roads.neighbor(of: node, inIndex ^ 1)
                guard from >= 0 else { continue }
                for outIndex in 0..<4 where outIndex != (inIndex ^ 1) {
                    guard roads.neighbor(of: node, outIndex) >= 0 else { continue }
                    let curve = CityLifeSystem.junctionCurve(center: roads.position(of: node),
                                                             incoming: RoadNetwork.direction(inIndex),
                                                             outgoing: RoadNetwork.direction(outIndex),
                                                             lane: roads.laneOffset, margin: intersectionMargin)
                    for k in 0...20 {
                        let t = Float(k) / 20
                        let p = CityLifeSystem.bezier(curve.0, curve.1, curve.2, t)
                        let tangent = 2 * (1 - t) * (curve.1 - curve.0) + 2 * t * (curve.2 - curve.1)
                        let forward = simd_normalize(tangent)
                        let right = RoadNetwork.right(of: forward)
                        let corners: [(Float, Float)] = [(1, 1), (1, -1), (-1, 1), (-1, -1)]
                        for (sx, sz) in corners {
                            let corner = p + right * sx + forward * (2.45 * sz)
                            if roads.isOnBlock(SIMD2<Float>(corner.x, corner.z)) { problems += 1 }
                        }
                    }
                }
            }
        }
        if problems > 0 {
            print("[CityLife] lane audit: \(problems) car-corner samples touch a curb")
        }
    }
    #endif

    // MARK: - Minimap

    func writeBlips(to feed: MinimapFeed) {
        for i in 0..<CityLifeSystem.trafficPoolSize where cars[i].active {
            feed.add(cars[i].position, heading: cars[i].forward, kind: .traffic)
        }
    }

    // MARK: - Car construction

    private struct BuiltCar {
        let node: SCNNode
        let wheels: [SCNNode?]
        let wheelRadius: Float
        let halfLength: Float
        let halfWidth: Float
        let kinematicShape: SCNPhysicsShape
        let dynamicShape: SCNPhysicsShape
    }

    /// A traffic car: clone of a loaded model (shared geometry) on a kinematic body,
    /// or a simple boxy placeholder if no car models loaded. Also builds the
    /// dynamic body it switches to when hit.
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

        root.addChildNode(ContactShadow.make(width: extents.x * 1.2, length: extents.z * 1.1))

        // Driving: rounded hull (like the player's chassis), so even sub-threshold
        // glancing contacts slide off the corners instead of catching.
        let shape = SCNPhysicsShape(shapes: [VehicleController.chassisShape(size: extents)],
                                    transforms: [NSValue(scnMatrix4: SCNMatrix4MakeTranslation(0, bodyLift, 0))])

        // Dynamic (after a hit): rounded hull reaching down to the tyres' contact
        // patch, so it rests at the right height and slides on its "wheels".
        let bottom: Float = 0.03
        let top = bodyLift + extents.y / 2
        let hullSize = SIMD3<Float>(extents.x, max(top - bottom, 0.4), extents.z)
        let hull = VehicleController.chassisShape(size: hullSize)
        let dynamicShape = SCNPhysicsShape(shapes: [hull], transforms: [
            NSValue(scnMatrix4: SCNMatrix4MakeTranslation(0, (top + bottom) / 2, 0))
        ])
        root.physicsBody = makeKinematicBody(shape)
        return BuiltCar(node: root, wheels: wheels, wheelRadius: radius, halfLength: extents.z / 2,
                        halfWidth: extents.x / 2, kinematicShape: shape, dynamicShape: dynamicShape)
    }

    /// Driving: moved by us every frame, solid to the player and their car.
    private static func makeKinematicBody(_ shape: SCNPhysicsShape) -> SCNPhysicsBody {
        let body = SCNPhysicsBody(type: .kinematic, shape: shape)
        body.categoryBitMask = PhysicsCategory.vehicle
        body.collisionBitMask = PhysicsCategory.player | PhysicsCategory.vehicle
        body.contactTestBitMask = 0
        body.friction = 0.2
        body.restitution = 0.3
        return body
    }

    /// After a hit: a real rigid body that is shunted, spins and slides to a stop.
    private static func makeDynamicBody(_ shape: SCNPhysicsShape) -> SCNPhysicsBody {
        let body = SCNPhysicsBody(type: .dynamic, shape: shape)
        body.mass = 1300
        body.friction = 0.6
        body.restitution = 0.25
        body.damping = 0.3
        body.angularDamping = 0.6
        body.angularVelocityFactor = SCNVector3(x: 0, y: 1, z: 0)     // spins, never flips
        body.categoryBitMask = PhysicsCategory.vehicle
        body.collisionBitMask = PhysicsCategory.all
        body.contactTestBitMask = 0
        return body
    }
}

// MARK: - Pedestrian geometry

/// Low-poly vertex-coloured people (~120 triangles): body (torso, arms, head,
/// hair) plus one leg mesh used for both legs, which swing from the hip.
/// One shared material, three draw calls per pedestrian.
enum Mannequin {
    static let hipHeight: Float = 0.9
    static let height: Float = 1.75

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

    static let bodyCollisionMask = PhysicsCategory.player

    /// Kinematic capsule (feet at the node origin) moved with the pedestrian every frame.
    static func makeBody(radius: Float) -> SCNPhysicsBody {
        let capsule = SCNCapsule(capRadius: CGFloat(radius), height: CGFloat(height))
        let shape = SCNPhysicsShape(shapes: [SCNPhysicsShape(geometry: capsule, options: nil)],
                                    transforms: [NSValue(scnMatrix4: SCNMatrix4MakeTranslation(0, height / 2, 0))])
        let body = SCNPhysicsBody(type: .kinematic, shape: shape)
        body.categoryBitMask = PhysicsCategory.pedestrian
        body.collisionBitMask = bodyCollisionMask
        body.contactTestBitMask = 0
        body.friction = 0
        body.restitution = 0
        return body
    }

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

// MARK: - Combat and carjacking hooks (render thread)

extension CityLifeSystem {
    /// The living pedestrian closest to the aim line within `maxDistance` and a cone
    /// of `coneCos` (cosine of the half-angle) round `direction`.
    func aimTarget(from origin: SIMD3<Float>, direction: SIMD3<Float>, maxDistance: Float,
                   coneCos: Float) -> (index: Int, point: SIMD3<Float>)? {
        var best: (Int, SIMD3<Float>)?
        var bestScore = Float.greatestFiniteMagnitude
        for i in 0..<CityLifeSystem.pedestrianPoolSize where pedestrians[i].active && !pedestrians[i].dead {
            let chest = pedestrians[i].position + SIMD3<Float>(0, pedestrians[i].tumble > 0.5 ? 0.25 : 1.25, 0)
            let offset = chest - origin
            let distance = simd_length(offset)
            guard distance > 0.3, distance < maxDistance else { continue }
            let alignment = simd_dot(offset / distance, direction)
            guard alignment > coneCos else { continue }
            // Prefer near the centre line, then near the shooter.
            let score = (1 - alignment) * 40 + distance * 0.05
            if score < bestScore {
                bestScore = score
                best = (i, chest)
            }
        }
        return best.map { (index: $0.0, point: $0.1) }
    }

    /// The nearest living, upright people within `radius` (Focus targets).
    func focusCandidates(near point: SIMD3<Float>, radius: Float, limit: Int) -> [(index: Int, position: SIMD3<Float>)] {
        var list: [(index: Int, position: SIMD3<Float>, distance: Float)] = []
        for i in 0..<CityLifeSystem.pedestrianPoolSize where pedestrians[i].active && !pedestrians[i].dead {
            guard pedestrians[i].tumble < 0.3 else { continue }
            let d = simd_distance(pedestrians[i].position, point)
            if d > 1 && d < radius { list.append((i, pedestrians[i].position, d)) }
        }
        list.sort { $0.distance < $1.distance }
        return list.prefix(limit).map { (index: $0.index, position: $0.position) }
    }

    /// Living pedestrians within `radius` of `point` (witnesses).
    func pedestrianCount(near point: SIMD3<Float>, radius: Float) -> Int {
        var count = 0
        for i in 0..<CityLifeSystem.pedestrianPoolSize where pedestrians[i].active && !pedestrians[i].dead {
            if simd_distance_squared(pedestrians[i].position, point) < radius * radius { count += 1 }
        }
        return count
    }

    /// Position of pedestrian `i` (for effects and the tour).
    func pedestrianPosition(_ i: Int) -> SIMD3<Float>? {
        guard i >= 0, i < CityLifeSystem.pedestrianPoolSize, pedestrians[i].active else { return nil }
        return pedestrians[i].position
    }

    /// The nearest living, standing pedestrian to `point` (screenshot tour).
    func nearestPedestrian(to point: SIMD3<Float>, beyond minimum: Float = 0) -> Int? {
        var best: Int?
        var bestDistance = Float.greatestFiniteMagnitude
        for i in 0..<CityLifeSystem.pedestrianPoolSize where pedestrians[i].active && !pedestrians[i].dead {
            guard pedestrians[i].tumble < 0.05 else { continue }
            let d = simd_distance(pedestrians[i].position, point)
            if d > minimum && d < bestDistance { bestDistance = d; best = i }
        }
        return best
    }

    /// A hit from the player: knocked down along `direction`; `lethal` keeps them down.
    func hitPedestrian(_ i: Int, direction: SIMD3<Float>, force: Float, lethal: Bool, from source: SIMD3<Float>,
                       downTime: Float = 0) {
        guard i >= 0, i < CityLifeSystem.pedestrianPoolSize, pedestrians[i].active, !pedestrians[i].dead else { return }
        endCrossing(i)
        var flat = SIMD3<Float>(direction.x, 0, direction.z)
        flat = simd_length(flat) > 1e-3 ? simd_normalize(flat) : SIMD3<Float>(0, 0, 1)
        pedestrians[i].velocity = flat * force + SIMD3<Float>(0, min(1 + force * 0.25, 2.6), 0)
        pedestrians[i].tumbleAxis = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), flat))
        pedestrians[i].mode = .knocked
        pedestrians[i].timer = -downTime          // recovers once the timer passes 2.8 s
        pedestrians[i].pause = 0
        pedestrians[i].dead = lethal
        pedestrians[i].panic = lethal ? 0 : 9
        pedestrians[i].fleeFrom = source
        if lethal { setPedestrianSolid(i, false) }
    }

    // MARK: Witnesses

    /// The living, upright person nearest `point` (within `radius`) who isn't
    /// already on the phone: the one who calls the police.
    func nearestWitness(to point: SIMD3<Float>, radius: Float) -> Int? {
        var best: Int?
        var bestDistance = radius
        for i in 0..<CityLifeSystem.pedestrianPoolSize where pedestrians[i].active && !pedestrians[i].dead {
            let mode = pedestrians[i].mode
            guard mode != .knocked, mode != .recovering, mode != .calling, mode != .surrendering,
                  mode != .fighting, mode != .staggering else { continue }
            let d = simd_distance(pedestrians[i].position, point)
            if d > 2 && d < bestDistance { bestDistance = d; best = i }
        }
        return best
    }

    func startCall(_ i: Int) {
        guard i >= 0, i < CityLifeSystem.pedestrianPoolSize, pedestrians[i].active else { return }
        endCrossing(i)
        pedestrians[i].fleeFrom = pedestrians[i].position
        pedestrians[i].mode = .calling
        pedestrians[i].timer = 12
        pedestrians[i].pause = 0
    }

    func isCalling(_ i: Int) -> Bool {
        i >= 0 && i < CityLifeSystem.pedestrianPoolSize && pedestrians[i].active && pedestrians[i].mode == .calling
    }

    /// Call done: they hang up and get away from the scene.
    func endCall(_ i: Int) {
        guard isCalling(i) else { return }
        startFlee(i, from: pedestrians[i].fleeFrom, duration: 7)
    }

    /// A car (traffic, parked-and-moving, police) running into `point` faster than
    /// 3.5 m/s: its velocity, for knocking the player down.
    func vehicleHitting(_ point: SIMD3<Float>, radius: Float, excluding ignored: Int = -1) -> SIMD3<Float>? {
        for k in threats.indices where threats[k].vehicle != ignored || ignored < 0 {
            let threat = threats[k]
            let relative = point - threat.position
            guard abs(relative.y) < 2 else { continue }
            let velocity = SIMD3<Float>(threat.velocity.x, 0, threat.velocity.z)
            let speed = simd_length(velocity)
            guard speed > 3.5 else { continue }
            let right = RoadNetwork.right(of: threat.forward)
            let dx = max(abs(simd_dot(relative, right)) - threat.halfWidth, 0)
            let dz = max(abs(simd_dot(relative, threat.forward)) - threat.halfLength, 0)
            if dx * dx + dz * dz < radius * radius { return velocity }
        }
        return nil
    }

    /// Everyone within `radius` of `point` (still standing) runs from it
    /// (except pedestrian `excluded`, and anyone mid-stagger).
    func panic(around point: SIMD3<Float>, radius: Float, except excluded: Int = -1) {
        for i in 0..<CityLifeSystem.pedestrianPoolSize where pedestrians[i].active && !pedestrians[i].dead {
            guard i != excluded else { continue }
            let mode = pedestrians[i].mode
            // Callers stay on the phone (GTA 6: witnesses film and phone it in).
            guard mode != .knocked, mode != .recovering, mode != .calling, mode != .staggering else { continue }
            let d = simd_distance(pedestrians[i].position, point)
            guard d < radius else { continue }
            if mode == .fleeing {
                pedestrians[i].timer = max(pedestrians[i].timer, 6)
                pedestrians[i].fleeFrom = point
                continue
            }
            startFlee(i, from: point, duration: Float.random(in: 7 ... 12, using: &rng))
        }
    }

    // MARK: Gunpoint and fist fights

    /// The player is pointing a gun at pedestrian `i` (call every frame while
    /// aimed): they freeze, hands up or cowering, facing the gun. Fighters drop
    /// the fight; the wounded and the fleeing keep going.
    func threaten(_ i: Int, from gun: SIMD3<Float>) {
        guard i >= 0, i < CityLifeSystem.pedestrianPoolSize, pedestrians[i].active, !pedestrians[i].dead else { return }
        switch pedestrians[i].mode {
        case .knocked, .recovering, .evading, .staggering, .wounded:
            return
        case .surrendering:
            pedestrians[i].timer = max(pedestrians[i].timer, 1.4)
            pedestrians[i].fleeFrom = gun
            return
        case .fleeing:
            // Running people mostly keep running; close up, they freeze.
            guard simd_distance(pedestrians[i].position, gun) < 7 else { return }
        default:
            break
        }
        endCrossing(i)
        pedestrians[i].mode = .surrendering
        pedestrians[i].timer = Float.random(in: 1.8 ... 2.6, using: &rng)
        pedestrians[i].fleeFrom = gun
        pedestrians[i].pause = 0
        pedestrians[i].punchTime = -1
    }

    /// People near someone waving a gun about back off and run (not the one at
    /// gunpoint, not those already frozen).
    func scare(around point: SIMD3<Float>, radius: Float, except excluded: Int) {
        for i in 0..<CityLifeSystem.pedestrianPoolSize where pedestrians[i].active && !pedestrians[i].dead {
            guard i != excluded else { continue }
            switch pedestrians[i].mode {
            case .walking, .waitingToCross, .crossing, .returning, .stunned:
                let d = simd_distance(pedestrians[i].position, point)
                guard d < radius else { continue }
                // Not everyone at once: the nearest react first.
                if Float.random(in: 0 ... 1, using: &rng) < 0.55 + 0.45 * (1 - d / radius) {
                    startFlee(i, from: point, duration: Float.random(in: 6 ... 10, using: &rng))
                }
            default:
                continue
            }
        }
    }

    enum MeleeOutcome {
        /// Rocked back (or blocked) but still standing.
        case staggered
        /// Stabbed: stumbles back holding their side.
        case wounded
        /// Punched out cold (gets up later).
        case downed
        /// Second stab: down for good.
        case killed
    }

    /// A punch or stab from the player at `attacker` (moving along `direction`).
    /// Punches take about three to put someone down; fighters block some and
    /// square up afterwards. The first stab makes them stagger back clutching
    /// their side; the second drops them.
    func meleeHit(_ i: Int, knife: Bool, from attacker: SIMD3<Float>, direction: SIMD3<Float>) -> MeleeOutcome {
        guard i >= 0, i < CityLifeSystem.pedestrianPoolSize, pedestrians[i].active, !pedestrians[i].dead else {
            return .staggered
        }
        var flat = SIMD3<Float>(direction.x, 0, direction.z)
        flat = simd_length(flat) > 1e-3 ? simd_normalize(flat) : SIMD3<Float>(0, 0, 1)
        let lying = pedestrians[i].mode == .knocked || pedestrians[i].mode == .recovering
        if knife {
            if pedestrians[i].wounded || lying {
                hitPedestrian(i, direction: flat, force: 1.6, lethal: true, from: attacker)
                return .killed
            }
            endCrossing(i)
            pedestrians[i].wounded = true
            pedestrians[i].health -= 55
            pedestrians[i].mode = .staggering
            pedestrians[i].velocity = flat * 2.6
            pedestrians[i].timer = 0.85
            pedestrians[i].staggerTime = 0
            pedestrians[i].fleeFrom = attacker
            pedestrians[i].punchTime = -1
            return .wounded
        }
        if lying {
            hitPedestrian(i, direction: flat, force: 1.2, lethal: false, from: attacker, downTime: 1.5)
            return .downed
        }
        // Squared up and not mid-swing: some punches are blocked.
        let blocked = pedestrians[i].mode == .fighting && pedestrians[i].punchTime < 0
            && Float.random(in: 0 ... 1, using: &rng) < 0.3
        pedestrians[i].health -= blocked ? 10 : Float.random(in: 28 ... 40, using: &rng)
        if pedestrians[i].health <= 0 {
            hitPedestrian(i, direction: flat, force: 3.4, lethal: false, from: attacker, downTime: 2.5)
            pedestrians[i].health = 45          // gets up groggy
            return .downed
        }
        endCrossing(i)
        let wasFighting = pedestrians[i].mode == .fighting
        pedestrians[i].mode = .staggering
        pedestrians[i].velocity = flat * (blocked ? 1.2 : 2.9)
        pedestrians[i].timer = blocked ? 0.3 : 0.55
        pedestrians[i].staggerTime = 0
        pedestrians[i].fleeFrom = attacker
        pedestrians[i].punchTime = -1
        // Someone already squaring up keeps at it (staggering hands back to fighting).
        if wasFighting { pedestrians[i].fighter = true }
        return .staggered
    }

    fileprivate func startFlee(_ i: Int, from point: SIMD3<Float>, duration: Float) {
        endCrossing(i)
        pedestrians[i].mode = .fleeing
        pedestrians[i].fleeFrom = point
        pedestrians[i].timer = duration
        pedestrians[i].pause = 0
        pedestrians[i].speed = max(pedestrians[i].speed, 1.4)
    }

    /// Dead bodies stop blocking the player; respawned people collide again.
    fileprivate func setPedestrianSolid(_ i: Int, _ solid: Bool) {
        guard let body = pedestrianRoots[i].physicsBody else { return }
        let category = solid ? PhysicsCategory.pedestrian : 0
        if body.categoryBitMask != category { body.categoryBitMask = category }
        let collision = solid ? Mannequin.bodyCollisionMask : 0
        if body.collisionBitMask != collision { body.collisionBitMask = collision }
    }

    // MARK: Carjacking

    /// Driver's door of AI car `i` (the car faces `forward`; its left side, +X when facing +Z).
    func driverDoor(ofCar i: Int) -> SIMD3<Float> {
        let forward = cars[i].forward
        let left = -RoadNetwork.right(of: forward)
        var door = cars[i].position + left * (cars[i].halfWidth + 0.45) + forward * 0.25
        door.y = roads.groundHeight(at: SIMD2<Float>(door.x, door.z))
        return door
    }

    /// An AI car (driving, slow or stopped) whose driver's door is within `radius`.
    func jackableCar(near point: SIMD3<Float>, within radius: Float) -> Int? {
        var best: Int?
        var bestDistance = radius
        for i in 0..<CityLifeSystem.trafficPoolSize where cars[i].active && cars[i].mode == .driving {
            guard cars[i].speed < 4.5, !jackedCars.contains(i) else { continue }
            let door = driverDoor(ofCar: i)
            let d = simd_length(SIMD2<Float>(door.x - point.x, door.z - point.z))
            if d < bestDistance { bestDistance = d; best = i }
        }
        return best
    }

    /// Stops car `i` where it is until `releaseJackedCar` (the player is pulling the driver out).
    func holdForJack(_ i: Int) {
        jackedCars.insert(i)
        cars[i].speed = 0
        cars[i].velocity = .zero
    }

    /// Pose and model of AI car `i` (model index into the vehicle list, paint index).
    func carPose(_ i: Int) -> (position: SIMD3<Float>, yaw: Float, model: Int) {
        (cars[i].position, atan2(cars[i].forward.x, cars[i].forward.z), i % max(vehicleModelCount, 1))
    }

    /// Pulls the driver out of car `i`: a pedestrian appears at the door, is thrown to
    /// the ground, gets up and runs.
    func ejectDriver(fromCar i: Int, puller: SIMD3<Float>) {
        let door = driverDoor(ofCar: i)
        // A free slot, or the farthest person from the action.
        var slot = -1
        var farthest: Float = -1
        for k in 0..<CityLifeSystem.pedestrianPoolSize {
            if !pedestrians[k].active { slot = k; break }
            let d = simd_distance(pedestrians[k].position, door)
            if d > farthest { farthest = d; slot = k }
        }
        guard slot >= 0 else { return }
        endCrossing(slot)
        let forward = cars[i].forward
        let left = -RoadNetwork.right(of: forward)
        let seat = cars[i].position + left * (cars[i].halfWidth * 0.4) + SIMD3<Float>(0, 0.4, 0)
        pedestrians[slot].active = true
        pedestrians[slot].visible = true
        pedestrians[slot].position = seat
        pedestrians[slot].yaw = atan2(left.x, left.z)
        pedestrians[slot].dead = false
        pedestrians[slot].tumble = 0.4
        pedestrians[slot].block = roads.nearestBlock(to: SIMD2<Float>(door.x, door.z))
        pedestrianRoots[slot].isHidden = false
        setPedestrianSolid(slot, true)
        // A driver who was shot just slumps out.
        let dead = cars[i].driverDead
        hitPedestrian(slot, direction: left - forward * 0.4, force: dead ? 1.2 : 3.4, lethal: dead, from: puller)
        pedestrians[slot].velocity.y = dead ? 0.6 : 1.6
    }

    /// A bullet hit something at `point` under `node`: if that's an AI car and
    /// the round came through the cabin (above the doors, between the
    /// pillars), it can hit the driver, who slumps; the car rolls to a stop
    /// and stays there. Returns true if the driver was killed.
    func shootTraffic(node: SCNNode, at point: SIMD3<Float>) -> Bool {
        var current: SCNNode? = node
        var index = -1
        while let n = current, index < 0 {
            if let k = carNodes.firstIndex(where: { $0 === n }) { index = k }
            current = n.parent
        }
        guard index >= 0, cars[index].active, !cars[index].driverDead else { return false }
        let relative = point - cars[index].position
        let along = simd_dot(relative, cars[index].forward)
        let height = relative.y
        guard height > 0.8, abs(along) < cars[index].halfLength * 0.55,
              Float.random(in: 0 ... 1) < 0.7 else { return false }
        cars[index].driverDead = true
        cars[index].normalCruise = max(cars[index].cruise, 1)
        cars[index].cruise = 0
        return true
    }

    /// Screenshot tour: the nearest standing pedestrian squares up to the player.
    @discardableResult
    func debugStartFight(near point: SIMD3<Float>) -> Bool {
        guard let i = nearestPedestrian(to: point, beyond: 0.5) else { return false }
        endCrossing(i)
        pedestrians[i].fighter = true
        pedestrians[i].mode = .fighting
        pedestrians[i].timer = 12
        pedestrians[i].attackTimer = 0.6
        pedestrians[i].punchTime = -1
        pedestrians[i].fleeFrom = point
        return true
    }

    /// The nearest driving AI car to `point` (screenshot tour).
    func nearestTrafficCar(to point: SIMD3<Float>) -> Int? {
        var best: Int?
        var bestDistance = Float.greatestFiniteMagnitude
        for i in 0..<CityLifeSystem.trafficPoolSize where cars[i].active && cars[i].mode == .driving && !jackedCars.contains(i) {
            let d = simd_distance(cars[i].position, point)
            if d < bestDistance { bestDistance = d; best = i }
        }
        return best
    }

    /// The jacked car is now the player's (a drivable copy took its place): drop it from traffic.
    func releaseJackedCar(_ i: Int) {
        jackedCars.remove(i)
        parkCar(i)
    }

    /// The jack was abandoned: the car drives on.
    func cancelJack(_ i: Int) {
        jackedCars.remove(i)
    }
}
