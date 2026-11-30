import Foundation
import SceneKit
import simd

/// Tunables for on-foot movement, vehicle interaction and the follow camera.
struct PlayerTuning {
    // Movement (m/s, m/s², rad/s)
    var walkSpeed: Float = 3.2
    var sprintSpeed: Float = 6.5
    /// Speeding up: gentle, so there's a sense of mass getting going.
    var walkAcceleration: Float = 7
    var sprintAcceleration: Float = 8.5
    /// Slowing down from a walk, and the longer skid out of a sprint.
    var stopDeceleration: Float = 11
    var sprintStopDeceleration: Float = 6
    var airAcceleration: Float = 3
    var jumpSpeed: Float = 5.2
    /// Max turn rate of the movement direction at walking / sprinting speed.
    var walkTurnRate: Float = 9
    var sprintTurnRate: Float = 3.6
    /// How quickly the movement direction chases the stick (before the rate limit).
    var turnSmoothing: Float = 10
    /// Reversing harder than this (≈ 130°) at speed plants the feet: brake first, then turn.
    var pivotAngle: Float = 2.3
    /// Facing follows the movement direction this sharply (the body lags the input a touch).
    var turnSharpness: Float = 9
    var stickDeadZone: Float = 0.12
    var killPlaneY: Float = -20

    // Lean
    /// Bank into turns: radians per m/s² of lateral acceleration (v·ω), capped at `maxBank`.
    var bankPerLateralAccel: Float = 0.022
    var maxBank: Float = 0.2
    /// Forward lean per m/s² of acceleration (back when braking), plus a sprint lean.
    var leanPerAccel: Float = 0.018
    var sprintLean: Float = 0.07

    // Camera
    var lookSensitivity: Float = 0.006        // radians per point of drag
    var footCameraHeight: Float = 0.7         // above capsule centre
    var footCameraDistance: Float = 5.5
    var driveCameraHeight: Float = 1.3        // above chassis centre
    var driveCameraDistance: Float = 8.5
    var sprintFOVBoost: Float = 0.25          // fraction of CameraRig.maxFieldOfViewBoost
    /// Resting pitch the driving camera settles back to behind the car.
    var driveCameraPitch: Float = -0.26
    /// Seconds after the last manual look before the driving camera recentres.
    var driveAlignDelay: Float = 0.8
    /// Recentre time (s) when crawling / at top speed: quicker the faster you go.
    var driveAlignSmoothTimeSlow: Float = 0.9
    var driveAlignSmoothTimeFast: Float = 0.32
    /// Spring-lag of the camera target (s): horizontal / vertical (vertical is
    /// softer so curbs, jumps and suspension don't jolt the view).
    var footFollowTime: Float = 0.06
    var footVerticalFollowTime: Float = 0.14
    var driveFollowTime: Float = 0.07
    var driveVerticalFollowTime: Float = 0.2
    /// Share of the walk's footstep bob the camera picks up.
    var cameraBobScale: Float = 0.6
    /// Radius of the sphere swept from the target to the camera (keeps the near plane out of walls).
    var cameraProbeRadius: Float = 0.25

    // Vehicles
    var interactRadius: Float = 3             // metres from a car door
    var maxEnterVehicleSpeedKmh: Float = 8
    var maxExitSpeedKmh: Float = 25
    var enterTimeout: TimeInterval = 1.2
    /// Climbing in (turn to the car, step to the door, slide into the seat).
    var boardingDuration: TimeInterval = 0.6
    /// Stepping out from the seat to the door.
    var exitDuration: TimeInterval = 0.5
}

/// Everything the human player controls: the on-foot character, the follow
/// camera, and getting in and out of vehicles.
///
/// State machine:
///
///     onFoot ─(Enter, ≤3 m from a door)─▶ enteringVehicle ─(at door)─▶ boarding ─(seated)─▶ driving
///        ▲                                                                                     │
///        └───────────────(stepped out)──────── exitingVehicle ◀────────(Exit, slow enough)──────┘
///
/// On foot, movement has momentum: speed ramps up and down at limited rates
/// (a sprint skids to a stop), the direction of travel turns at a limited,
/// speed-dependent rate (and a hard reversal brakes first), the body banks
/// into turns and leans with acceleration, and the head turns toward where the
/// camera looks. Getting in, the character walks to the door, turns to the
/// car and slides into the seat while the camera glides over to the car's
/// framing; getting out reverses it. Controls hand over at the end of each.
///
/// All methods run on SceneKit's render thread (see `GameLoop`).
final class PlayerController {
    enum State {
        case onFoot
        /// Walking to a traffic car's door, then hauling the driver out (`atDoor` from then).
        case jacking(car: Int, elapsed: TimeInterval, atDoor: TimeInterval?)
        /// Walking to a locked parked car, then working the slim jim.
        case breakingIn(any Drivable, elapsed: TimeInterval, atDoor: TimeInterval?)
        case enteringVehicle(any Drivable, elapsed: TimeInterval)
        case boarding(any Drivable, elapsed: TimeInterval)
        case driving(any Drivable)
        case exitingVehicle(elapsed: TimeInterval)
        /// Knocked down (hit by a car, a hard fall): a tumbling rigid body until it settles.
        case ragdoll(elapsed: TimeInterval, settled: TimeInterval)
        /// Back on her feet: from the lying pose to upright.
        case gettingUp(elapsed: TimeInterval, from: SIMD3<Float>, lying: simd_quatf)
        /// WASTED: limp on the ground, then respawn.
        case dead(elapsed: TimeInterval)
        /// BUSTED: hands up, then taken away.
        case arrested(elapsed: TimeInterval)
        /// Back after WASTED: sitting on a bench, cinematic camera, until any control is touched.
        case resting(elapsed: TimeInterval)
        /// Getting up off the bench.
        case standingUp(elapsed: TimeInterval)
    }

    /// 0 … 1: the screen fading to black (WASTED → wake-up).
    private(set) var screenFade: Float = 0
    /// Sitting after a respawn: cinematic camera, HUD hidden.
    var isCinematic: Bool {
        switch state {
        case .resting, .standingUp: return true
        default: return false
        }
    }
    /// Where she wakes up: a plaza bench seat (world, on the seat) and the way it faces.
    private var wakeSeat: (position: SIMD3<Float>, facing: Float)?
    private var cinematicYaw: Float = 0

    private(set) var state: State = .onFoot
    let avatar: PlayerAvatar
    let cameraRig: CameraRig
    var tuning: PlayerTuning

    private let world: GameWorld
    private let spawnPoint: SIMD3<Float>
    /// Facing angle about +Y. π faces -Z (toward the test block at spawn).
    private var heading: Float = Float.pi
    private var interactTarget: (any Drivable)?
    /// AI car whose driver could be pulled out (when no parked car is in reach).
    private var jackTarget: Int?

    /// Health, stamina and Focus (GTA 6's three meters).
    private(set) var vitals = PlayerVitals()
    /// Pistol magazine and spare rounds ("17/85" on the HUD); a 1.3 s reload.
    static let magazineSize = 17
    static let spareRounds = 85
    private(set) var magazine = PlayerController.magazineSize
    private(set) var spare = PlayerController.spareRounds
    private(set) var reloadTime: Float = 0
    /// 0 … 1 while police are cuffing her (hands up), from `PoliceDispatch`.
    var arrestProgress: Float = 0
    /// Screenshot tour: the next break-in always trips the alarm.
    var forceAlarm = false
    /// Slim jim progress 0 … 1 (the pink gauge), nil when not breaking in.
    private(set) var lockpickProgress: Float?
    /// No car-hit damage for a moment after getting up / out of a car.
    private var damageGrace: Float = 0
    private var fallSpeed: Float = 0
    /// 0 … 1: the over-the-shoulder aiming camera (pistol raised, or Focus with it out).
    private var aimBlend: Float = 0

    // Combat.
    private var fireCooldown: Float = 0
    /// Gunpoint: seconds the gun has been on someone; cooldowns for the
    /// bystanders backing off and the 911 call.
    private var brandishTime: Float = 0
    private var scareCooldown: Float = 0
    private var brandishReportCooldown: Float = 0
    /// Driven car's velocity last frame (crash shake); nil on foot.
    private var lastDriveVelocity: SIMD3<Float>?
    private var meleeTime: Float = -1          // < 0: no swing in progress
    private var meleeHitDone = false
    private(set) var isAiming = false
    private var aimHold: Float = 0
    private var driverEjected = false
    private var isGrounded = false
    private var isSprinting = false

    // Momentum.
    private var moveSpeed: Float = 0
    private var moveYaw: Float = Float.pi
    private var yawRate: Float = 0
    private var acceleration: Float = 0

    // Scripted transitions (boarding / exiting).
    private var transitionFrom = SIMD3<Float>(repeating: 0)
    private var transitionDoor = SIMD3<Float>(repeating: 0)
    private var transitionTo = SIMD3<Float>(repeating: 0)

    init(world: GameWorld, spawnPoint: SIMD3<Float>, character: CharacterAsset? = nil,
         pistol: SCNNode? = nil, knife: SCNNode? = nil) {
        let tuning = PlayerTuning()
        self.tuning = tuning
        self.world = world
        self.spawnPoint = spawnPoint
        self.avatar = PlayerAvatar()
        self.cameraRig = CameraRig(focusPoint: spawnPoint + SIMD3<Float>(0, tuning.footCameraHeight, 0),
                                   distance: tuning.footCameraDistance)

        if let character {
            avatar.attach(character)
            avatar.attachWeapons(pistol: pistol, knife: knife)
        }
        cameraRig.obstructionTest = PlayerController.makeObstructionTest(world: world, radius: tuning.cameraProbeRadius)
        avatar.node.simdPosition = spawnPoint
        avatar.setHeading(heading)
        world.scene.rootNode.addChildNode(avatar.node)
        world.scene.rootNode.addChildNode(cameraRig.rootNode)
    }

    // MARK: - HUD-facing state

    /// Held weapon (`CharacterRig.Weapon` raw value).
    var weapon: Int { avatar.weapon.rawValue }
    var hasWeapons: Bool { avatar.hasWeapons }

    /// Puts the player (on foot) at `position` facing `heading` (radians about +Y,
    /// 0 = +Z), with the camera behind. For the screenshot tour / debugging.
    func debugTeleport(to position: SIMD3<Float>, heading newHeading: Float, cameraPitch: Float = -0.2) {
        if vitals.isDead { vitals.restore() }
        forceOnFoot()
        avatar.activate(at: position + SIMD3<Float>(0, avatar.halfHeight + 0.05, 0))
        heading = newHeading
        avatar.setHeading(newHeading)
        cameraRig.setOrbit(yaw: newHeading + Float.pi, pitch: cameraPitch)
    }

    /// Unarmed → pistol → knife → unarmed.
    private func cycleWeapon() {
        let order: [CharacterRig.Weapon] = [.none, .pistol, .knife]
        let index = order.firstIndex(of: avatar.weapon) ?? 0
        avatar.weapon = order[(index + 1) % order.count]
    }

    var controlMode: ControlMode {
        if case .driving = state { return .driving }
        return .onFoot
    }

    /// Label for the context button, or nil when it should be hidden.
    var interactPrompt: String? {
        switch state {
        case .onFoot:
            if let interactTarget { return interactTarget.isLocked ? "Break in" : "Enter" }
            return jackTarget == nil ? nil : "Jack"
        case .driving(let vehicle):
            if (vehicle as? VehicleController)?.isFlipped == true { return "Exit" }
            return abs(vehicle.speedKmh) <= tuning.maxExitSpeedKmh ? "Exit" : nil
        case .enteringVehicle, .boarding, .exitingVehicle, .jacking, .breakingIn,
             .ragdoll, .gettingUp, .dead, .arrested, .resting, .standingUp:
            return nil
        }
    }

    /// The car she's in is on its roof or side (the HUD drops the pedals).
    var drivenCarWrecked: Bool {
        if case .driving(let vehicle) = state { return (vehicle as? VehicleController)?.isFlipped == true }
        return false
    }

    /// Knocked down, getting up, dead or arrested: no control.
    var isIncapacitated: Bool {
        switch state {
        case .ragdoll, .gettingUp, .dead, .arrested, .resting, .standingUp: return true
        default: return false
        }
    }

    var isDead: Bool {
        if case .dead = state { return true }
        return false
    }

    /// Damage from anything (police bullets, cars, falls). `knock` sends her
    /// flying as a ragdoll; `cover` scales it while she's in a car.
    func takeDamage(_ amount: Float, knock: SIMD3<Float>? = nil) {
        switch state {
        case .dead, .arrested, .resting, .standingUp: return
        default: break
        }
        var hit = amount
        if case .driving = state { hit *= 0.6 }
        let died = vitals.damage(hit)
        // A jolt, not a permanent nudge of the view.
        cameraRig.shake(min(0.2 + hit / 45, 0.65), rate: 20)
        cameraRig.punch(fov: 1.6)
        if died {
            die(knock: knock ?? SIMD3<Float>(0, 0.5, 0))
        } else if let knock {
            knockDown(velocity: knock)
        }
    }

    /// A pedestrian's punch landed (they fight back when hit).
    func takePunch(from attacker: SIMD3<Float>) {
        guard case .onFoot = state else { return }
        takeDamage(Float.random(in: 6 ... 10))
        cameraRig.shake(0.22, rate: 22)
    }

    /// Send her tumbling (from on foot or any scripted move).
    func knockDown(velocity: SIMD3<Float>) {
        switch state {
        case .ragdoll, .dead, .arrested: return
        case .driving, .boarding: return            // safe in the car
        default: break
        }
        forceOnFoot()
        vitals.endFocus()
        cameraRig.shake(0.5, rate: 12)
        let flat = SIMD3<Float>(velocity.x, 0, velocity.z)
        let speed = simd_length(flat)
        let axis = speed > 0.1 ? simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), flat / speed)) : SIMD3<Float>(1, 0, 0)
        avatar.beginRagdoll(velocity: velocity, spin: axis * (2.5 + speed * 0.45)
                                + SIMD3<Float>(0, Float.random(in: -1.5 ... 1.5), 0))
        state = .ragdoll(elapsed: 0, settled: 0)
        print("[Player] knocked down at \(Int(speed)) m/s, health \(Int(vitals.health))")
    }

    /// WASTED: limp, the wanted level is dropped, respawn after the banner.
    private func die(knock: SIMD3<Float>) {
        if case .driving = state { forceOnFoot() }
        if case .boarding = state { forceOnFoot() }
        if !avatar.isRagdoll {
            forceOnFoot()
            avatar.beginRagdoll(velocity: knock, spin: SIMD3<Float>(Float.random(in: -2 ... 2), 0, Float.random(in: -2 ... 2)))
        }
        vitals.endFocus()
        state = .dead(elapsed: 0)
        world.wanted.wasted()
        print("[Player] wasted")
    }

    private func updateGroundShadow() {
        let visible: Bool
        switch state {
        case .onFoot, .jacking, .breakingIn, .enteringVehicle, .exitingVehicle, .arrested, .resting, .standingUp, .gettingUp:
            visible = avatar.node.opacity > 0.5
        default:
            visible = false
        }
        let feet = avatar.worldPosition - SIMD3<Float>(0, avatar.halfHeight, 0)
        groundShadow.update(feet: feet, visible: visible, sun: world.environment.sunVisibility,
                            physicsWorld: world.scene.physicsWorld)
    }

    /// After WASTED: on a plaza bench facing the fountain, everything restored,
    /// the camera slowly circling until a control is touched.
    private func wakeUp() {
        respawn()
        let seat = wakeSeat ?? PlayerController.plazaBench(near: spawnPoint)
        wakeSeat = seat
        // Feet on the plaza floor; the seated pose drops her hips onto the seat.
        avatar.activate(at: SIMD3<Float>(seat.position.x, seat.position.y - 0.45 + avatar.halfHeight + 0.05,
                                         seat.position.z))
        heading = seat.facing
        avatar.setHeading(heading)
        avatar.sit = 1
        setHorizontalVelocity(.zero)
        screenFade = 1
        cinematicYaw = heading + Float.pi + 0.9       // front three-quarter view
        cameraRig.baseFieldOfView = 36
        cameraRig.setOrbit(yaw: cinematicYaw, pitch: -0.06)
        state = .resting(elapsed: 0)
        print("[Player] came round on a bench")
    }

    /// The plaza benches ring the fountain (r 7.6 m, every 45°, facing it):
    /// the one nearest `point`. Seat surface 0.45 m above the plaza floor.
    private static func plazaBench(near point: SIMD3<Float>) -> (position: SIMD3<Float>, facing: Float) {
        var best = SIMD3<Float>(0, 0, 7.6)
        var bestDistance = Float.greatestFiniteMagnitude
        for k in 0..<8 {
            let angle = Float(k) / 8 * 2 * Float.pi
            let p = SIMD3<Float>(cos(angle), 0, sin(angle)) * 7.6
            let d = simd_distance(SIMD2<Float>(p.x, p.z), SIMD2<Float>(point.x, point.z))
            if d < bestDistance { bestDistance = d; best = p }
        }
        let floor: Float = 0.15                        // plaza slab (sidewalk height)
        let outward = simd_normalize(best)
        let seat = best + outward * 0.05 + SIMD3<Float>(0, floor + 0.45, 0)
        return (seat, atan2(-outward.x, -outward.z))
    }

    /// Hospital: full health, ammo back, police gone.
    private func respawn() {
        avatar.action = .none
        avatar.activate(at: spawnPoint)
        heading = Float.pi
        avatar.setHeading(heading)
        moveYaw = heading
        moveSpeed = 0
        vitals.restore()
        magazine = PlayerController.magazineSize
        spare = PlayerController.spareRounds
        reloadTime = 0
        damageGrace = 2
        world.police?.standDownAll()
        screenFade = 0
        avatar.sit = 0
        state = .onFoot
    }

    /// Screenshot tour: down to `health` at once.
    func debugSetHealth(_ health: Float) {
        let missing = vitals.health - health
        if missing > 0 { _ = vitals.damage(missing) }
    }

    func debugStartFocus() {
        if !vitals.isFocusing { vitals.toggleFocus() }
    }

    func debugSpendStamina(_ amount: Float) { vitals.spend(amount) }

    func debugEndFocus() { vitals.endFocus() }

    func debugHeal() { vitals.restore() }

    /// Screenshot tour: draw the weapon wheel (-1 closed, 0…5 highlighted, 6 open).
    var debugWheelSlot = -1
    /// The weapon wheel is up (set from input each frame; the tour's debug wheel counts).
    private(set) var weaponWheelOpen = false
    /// Soft contact shadow kept on the ground under her (see `GroundedShadow`).
    private lazy var groundShadow = GroundedShadow(scene: world.scene, size: 0.78)

    /// Screenshot tour: hold the pistol up without firing.
    var debugAimOnly = false
    /// Screenshot tour: police rounds don't hurt (a 4-star shootout would end the tour early).
    var debugIgnorePolice = false

    func debugSetWeapon(_ weapon: CharacterRig.Weapon) {
        guard avatar.hasWeapons || weapon == .none else { return }
        avatar.weapon = weapon
    }

    /// On foot and not moving (police can make an arrest).
    var isStandingStill: Bool {
        if case .onFoot = state { return moveSpeed < 0.6 }
        return false
    }

    /// Arrested: hands up while the BUSTED banner shows, then back at the
    /// spawn point, unarmed.
    func busted() {
        forceOnFoot()
        vitals.endFocus()
        avatar.weapon = .none
        avatar.action = .handsUp
        state = .arrested(elapsed: 0)
    }

    /// Out of any car or scripted move at once (arrest, tour, debugging).
    private func forceOnFoot() {
        switch state {
        case .driving(let vehicle), .boarding(let vehicle, _):
            vehicle.isOccupied = false
            vehicle.input = .neutral
            avatar.activate(at: vehicle.exitPosition())
        case .jacking(let car, _, _):
            world.cityLife?.cancelJack(car)
        case .exitingVehicle, .enteringVehicle, .breakingIn:
            avatar.activate(at: avatar.worldPosition + SIMD3<Float>(0, 0.2, 0))
        case .ragdoll, .dead, .gettingUp:
            let position = avatar.worldPosition
            let ground = world.roads?.groundHeight(at: SIMD2<Float>(position.x, position.z)) ?? 0
            avatar.activate(at: SIMD3<Float>(position.x, max(position.y, ground + avatar.halfHeight + 0.05), position.z))
        case .onFoot, .arrested:
            break
        case .resting, .standingUp:
            avatar.sit = 0
            screenFade = 0
            cameraRig.baseFieldOfView = CameraRig.defaultFieldOfView
        }
        lockpickProgress = nil
        avatar.action = .none
        meleeTime = -1
        endAiming()
        state = .onFoot
        moveSpeed = 0
    }

    /// Screenshot tour: start pulling the driver out of AI car `car` right away.
    func debugJack(car: Int) {
        guard case .onFoot = state, let life = world.cityLife else { return }
        life.holdForJack(car)
        driverEjected = false
        state = .jacking(car: car, elapsed: 0, atDoor: nil)
    }

    /// Where the player is: the car while driving (or climbing in), otherwise the character.
    var focusPosition: SIMD3<Float> {
        switch state {
        case .driving(let vehicle), .boarding(let vehicle, _): return vehicle.worldPosition
        default: return avatar.worldPosition
        }
    }

    /// Velocity of the player (or their car), m/s.
    var focusVelocity: SIMD3<Float> {
        if case .driving(let vehicle) = state { return vehicle.velocity }
        guard let v = avatar.node.physicsBody?.velocity else { return .zero }
        return SIMD3<Float>(v.x, v.y, v.z)
    }

    /// Horizontal unit vector the player (or their car) faces.
    var focusForward: SIMD3<Float> {
        if case .driving(let vehicle) = state { return vehicle.forwardDirection }
        return SIMD3<Float>(sin(heading), 0, cos(heading))
    }

    /// The car being driven, if any (so AI traffic can tell it from parked cars).
    var drivenVehicle: (any Drivable)? {
        if case .driving(let vehicle) = state { return vehicle }
        return nil
    }

    var vehicleSpeedKmh: Float {
        if case .driving(let vehicle) = state { return vehicle.speedKmh }
        return 0
    }

    // MARK: - Per-frame update (before physics)

    /// `deltaTime` is game time (slowed during Focus); `realDeltaTime` drives the
    /// meters and the Focus drain.
    func update(deltaTime: TimeInterval, realDeltaTime: TimeInterval? = nil, input: InputSnapshot) {
        weaponWheelOpen = (input.weaponWheelOpen || debugWheelSlot >= 0) && controlMode == .onFoot
        defer { updateGroundShadow() }
        cameraRig.addLook(input.look, sensitivity: tuning.lookSensitivity)
        let real = Float(realDeltaTime ?? deltaTime)
        vitals.update(deltaTime: real, sprinting: isSprinting && moveSpeed > tuning.walkSpeed && controlMode == .onFoot)
        damageGrace -= Float(deltaTime)
        if reloadTime > 0 {
            reloadTime -= Float(deltaTime)
            if reloadTime <= 0 {
                let rounds = min(PlayerController.magazineSize - magazine, spare)
                magazine += rounds
                spare -= rounds
            }
        }
        if input.focusPressed, !isIncapacitated { vitals.toggleFocus() }

        switch state {
        case .onFoot:
            if input.weaponPressed, avatar.hasWeapons, meleeTime < 0 { cycleWeapon() }
            if let raw = input.weaponSelected, avatar.hasWeapons || raw == 0, meleeTime < 0,
               let weapon = CharacterRig.Weapon(rawValue: raw), weapon != avatar.weapon {
                avatar.weapon = weapon
            }
            updateOnFoot(deltaTime: deltaTime, input: input)
            guard case .onFoot = state else { break }          // knocked down this frame
            updateCombat(deltaTime: Float(deltaTime), input: input)
            if input.interactPressed, meleeTime < 0 {
                if let vehicle = interactTarget {
                    interactTarget = nil
                    endAiming()
                    state = vehicle.isLocked ? .breakingIn(vehicle, elapsed: 0, atDoor: nil)
                        : .enteringVehicle(vehicle, elapsed: 0)
                    if vehicle.isLocked { cameraRig.dollyIn(0.8, hold: 2.2) }     // close on the slim jim
                } else if let car = jackTarget, let life = world.cityLife {
                    jackTarget = nil
                    endAiming()
                    life.holdForJack(car)
                    driverEjected = false
                    state = .jacking(car: car, elapsed: 0, atDoor: nil)
                    cameraRig.dollyIn(0.9, hold: 1.8)                            // in close for the pull-out
                }
            }

        case .jacking(let car, let elapsed, let atDoor):
            updateJacking(car, elapsed: elapsed + deltaTime, atDoor: atDoor, deltaTime: deltaTime)

        case .breakingIn(let vehicle, let elapsed, let atDoor):
            updateBreakingIn(vehicle, elapsed: elapsed + deltaTime, atDoor: atDoor, deltaTime: deltaTime)

        case .enteringVehicle(let vehicle, let elapsed):
            updateEntering(vehicle, elapsed: elapsed + deltaTime, deltaTime: deltaTime)

        case .boarding(let vehicle, let elapsed):
            updateBoarding(vehicle, elapsed: elapsed + deltaTime, deltaTime: deltaTime)

        case .driving(let vehicle):
            // Upside down / on its side: nothing to drive, just get out.
            let wrecked = (vehicle as? VehicleController)?.isFlipped == true
            vehicle.input = wrecked ? .neutral : vehicleInput(from: input)
            if input.interactPressed, wrecked || abs(vehicle.speedKmh) <= tuning.maxExitSpeedKmh {
                beginExit(vehicle)
            }

        case .exitingVehicle(let elapsed):
            updateExiting(elapsed: elapsed + deltaTime, deltaTime: deltaTime)

        case .ragdoll(let elapsed, let settled):
            updateRagdoll(elapsed: elapsed + deltaTime, settled: settled, deltaTime: deltaTime)

        case .gettingUp(let elapsed, let from, let lying):
            updateGettingUp(elapsed: elapsed + deltaTime, from: from, lying: lying, deltaTime: deltaTime)

        case .dead(let elapsed):
            let t = elapsed + deltaTime
            avatar.actionPhase = Float(t) * 0.25          // the flail dies down
            avatar.updateAnimation(groundSpeed: 0, isSprinting: false, isGrounded: false, deltaTime: Float(deltaTime) * 0.3)
            // WASTED holds, the screen fades to black, then she comes round on a bench.
            screenFade = Float(min(max((t - 3.0) / 0.8, 0), 1))
            if avatar.worldPosition.y < tuning.killPlaneY {
                respawn()
            } else if t > 4.0 {
                wakeUp()
            } else {
                state = .dead(elapsed: t)
            }

        case .resting(let elapsed):
            let t = elapsed + deltaTime
            setHorizontalVelocity(.zero)
            avatar.sit = 1
            avatar.updateAnimation(groundSpeed: 0, isSprinting: false, isGrounded: true, deltaTime: Float(deltaTime))
            screenFade = Float(max(0, 1 - (t - 0.35) / 1.6))
            // Any touch takes control back (after the fade, so it isn't skipped by accident).
            let touched = input.move != .zero || input.look != .zero || input.jumpPressed || input.attackPressed
                || input.interactPressed || input.sprint || input.focusPressed || input.weaponPressed
                || input.weaponSelected != nil
            if t > 1.2, touched {
                state = .standingUp(elapsed: 0)
            } else {
                state = .resting(elapsed: t)
            }

        case .standingUp(let elapsed):
            let t = elapsed + deltaTime
            setHorizontalVelocity(.zero)
            screenFade = 0
            avatar.sit = Float(max(0, 1 - t / 0.9))
            avatar.updateAnimation(groundSpeed: 0, isSprinting: false, isGrounded: true, deltaTime: Float(deltaTime))
            if t > 0.9 {
                avatar.sit = 0
                cameraRig.baseFieldOfView = CameraRig.defaultFieldOfView
                cameraRig.setOrbit(yaw: heading + Float.pi, pitch: -0.2)
                state = .onFoot
            } else {
                state = .standingUp(elapsed: t)
            }

        case .arrested(let elapsed):
            let t = elapsed + deltaTime
            setHorizontalVelocity(.zero)
            avatar.action = .handsUp
            avatar.updateAnimation(groundSpeed: 0, isSprinting: false, isGrounded: true, deltaTime: Float(deltaTime))
            if t > 3.2 {
                avatar.action = .none
                avatar.activate(at: spawnPoint)
                heading = Float.pi
                avatar.setHeading(heading)
                moveSpeed = 0
                state = .onFoot
            } else {
                state = .arrested(elapsed: t)
            }
        }
    }

    // MARK: - Ragdoll

    private func updateRagdoll(elapsed: TimeInterval, settled: TimeInterval, deltaTime: TimeInterval) {
        let dt = Float(deltaTime)
        let motion = avatar.ragdollMotion
        avatar.actionPhase = Float(elapsed)
        avatar.updateAnimation(groundSpeed: 0, isSprinting: false, isGrounded: false, deltaTime: dt)
        let calm = motion.linear < 0.7 && motion.angular < 1.5
        let still = calm ? settled + deltaTime : 0
        if avatar.worldPosition.y < tuning.killPlaneY {
            respawn()
            return
        }
        if (elapsed > 0.6 && still > 0.45) || elapsed > 6 {
            let pose = avatar.freezeRagdoll()
            heading = pose.heading
            moveYaw = heading
            avatar.action = .getUp
            avatar.actionPhase = 0
            state = .gettingUp(elapsed: 0, from: pose.position, lying: pose.orientation)
        } else {
            state = .ragdoll(elapsed: elapsed, settled: still)
        }
    }

    /// Rolls upright and rises over 0.8 s, then back to normal control.
    private func updateGettingUp(elapsed: TimeInterval, from: SIMD3<Float>, lying: simd_quatf, deltaTime: TimeInterval) {
        let length: TimeInterval = 0.85
        let t = Float(min(elapsed / length, 1))
        let k = t * t * (3 - 2 * t)
        let ground = world.roads?.groundHeight(at: SIMD2<Float>(from.x, from.z)) ?? 0
        let standing = SIMD3<Float>(from.x, max(ground, from.y - avatar.halfHeight) + avatar.halfHeight + 0.03, from.z)
        let upright = simd_quatf(angle: 0, axis: SIMD3<Float>(0, 1, 0))
        avatar.setScriptedTransform(position: simd_mix(from, standing, SIMD3<Float>(repeating: k)),
                                    orientation: simd_slerp(lying, upright, k))
        avatar.actionPhase = t
        avatar.updateAnimation(groundSpeed: 0, isSprinting: false, isGrounded: t > 0.6, deltaTime: Float(deltaTime))
        if elapsed >= length {
            avatar.action = .none
            avatar.activate(at: standing)
            avatar.setHeading(heading)
            moveSpeed = 0
            damageGrace = 1
            state = .onFoot
        } else {
            state = .gettingUp(elapsed: elapsed, from: from, lying: lying)
        }
    }

    // MARK: - Camera (after physics, so it tracks this frame's positions)

    func updateCamera(deltaTime: TimeInterval) {
        let dt = Float(deltaTime)
        switch state {
        case .driving(let vehicle), .boarding(let vehicle, _):
            let speed = abs(vehicle.speedKmh)
            let speedFraction = min(speed / max(vehicle.spec.topSpeedKmh, 1), 1)
            // Settle behind the direction of travel: mostly the velocity (so a
            // drift or slide doesn't swing the camera off), blended with the nose.
            // In reverse it stays behind the rear bumper.
            var direction = vehicle.forwardDirection
            let velocity = vehicle.velocity
            let flat = SIMD3<Float>(velocity.x, 0, velocity.z)
            let flatSpeed = simd_length(flat)
            if flatSpeed > 2, simd_dot(flat / flatSpeed, direction) > 0.25 {
                direction = simd_normalize(direction * 0.35 + (flat / flatSpeed) * 0.65)
            }
            let behindCar: Float? = speed > 4 ? atan2(-direction.x, -direction.z) : nil
            let smoothTime = tuning.driveAlignSmoothTimeSlow
                + (tuning.driveAlignSmoothTimeFast - tuning.driveAlignSmoothTimeSlow) * min(speedFraction * 2, 1)
            cameraRig.autoAlignDelay = tuning.driveAlignDelay
            cameraRig.followSmoothTime = tuning.driveFollowTime
            cameraRig.verticalSmoothTime = tuning.driveVerticalFollowTime
            // Crashes: a sudden change of velocity (far beyond braking) shakes the view.
            if let last = lastDriveVelocity, dt > 0 {
                let change = simd_length(velocity - last)
                if change > 3.2 {
                    cameraRig.shake(min((change - 2.4) / 13, 0.7), rate: 15)
                    cameraRig.punch(fov: -min(change / 6, 2.5))
                }
            }
            lastDriveVelocity = velocity
            cameraRig.motionSpeed = speedFraction
            cameraRig.update(deltaTime: dt,
                             target: vehicle.worldPosition + SIMD3<Float>(0, tuning.driveCameraHeight, 0),
                             distance: tuning.driveCameraDistance,
                             alignYaw: behindCar,
                             alignSmoothTime: smoothTime,
                             alignPitch: tuning.driveCameraPitch,
                             fovBoost: speedFraction)
        case .resting, .standingUp:
            // Cinematic: low, long lens, slowly circling round the bench.
            let position = avatar.worldPosition
            lastDriveVelocity = nil
            cameraRig.motionSpeed = 0
            if case .resting = state { cinematicYaw += dt * 0.045 }
            cameraRig.setAngles(yaw: cinematicYaw, pitch: -0.05)
            cameraRig.followSmoothTime = 0.4
            cameraRig.verticalSmoothTime = 0.4
            cameraRig.update(deltaTime: dt, target: position + SIMD3<Float>(0, -0.15, 0), distance: 3.4,
                             alignYaw: nil, fovBoost: 0)
        case .onFoot, .enteringVehicle, .exitingVehicle, .jacking, .breakingIn,
             .ragdoll, .gettingUp, .dead, .arrested:
            let position = avatar.worldPosition
            lastDriveVelocity = nil
            cameraRig.motionSpeed = isSprinting ? 0.12 : 0
            cameraRig.autoAlignDelay = 1.2
            cameraRig.followSmoothTime = tuning.footFollowTime
            cameraRig.verticalSmoothTime = tuning.footVerticalFollowTime
            // Aiming: in close over the right shoulder, so the reticle (screen
            // centre) is clear of her and marks where the shot goes.
            let aimingCamera = isAiming || (vitals.isFocusing && avatar.weapon == .pistol && !isIncapacitated)
            aimBlend += ((aimingCamera ? 1 : 0) - aimBlend) * smoothingFactor(9, dt)
            cameraRig.pitchRange = aimBlend > 0.5 ? -0.95 ... 0.45 : -1.25 ... 0.28
            // Subtle footstep micro-bob, in step with the walk, in the camera's frame.
            let bob = avatar.footstepBob * tuning.cameraBobScale * (1 - aimBlend * 0.7)
            let yaw = cameraRig.yaw
            let cameraRight = SIMD3<Float>(cos(yaw), 0, -sin(yaw))
            let shoulder = cameraRight * (0.68 * aimBlend) + SIMD3<Float>(0, 0.1 * aimBlend, 0)
            cameraRig.update(deltaTime: dt,
                             target: position + SIMD3<Float>(0, tuning.footCameraHeight, 0),
                             distance: tuning.footCameraDistance + (2.5 - tuning.footCameraDistance) * aimBlend,
                             alignYaw: nil,
                             fovBoost: isSprinting ? tuning.sprintFOVBoost * min(moveSpeed / tuning.sprintSpeed, 1) : 0,
                             offset: shoulder + cameraRight * bob.x + SIMD3<Float>(0, bob.y, 0))
            // Pulled in tight by a wall: fade her out instead of filling the screen with her head.
            let eye = cameraRig.cameraNode.presentation.simdWorldPosition
            let head = position + SIMD3<Float>(0, avatar.halfHeight * 0.75, 0)
            let near = simd_distance(eye, head)
            let opacity = CGFloat(min(max((near - 0.55) / 0.6, 0.12), 1))
            if abs(avatar.node.opacity - opacity) > 0.02 { avatar.node.opacity = opacity }
        }
        if controlMode == .driving, avatar.node.opacity < 1 { avatar.node.opacity = 1 }
    }

    // MARK: - On foot

    private func updateOnFoot(deltaTime: TimeInterval, input: InputSnapshot) {
        guard let body = avatar.node.physicsBody else { return }
        let dt = Float(deltaTime)
        guard dt > 0 else { return }
        let position = avatar.node.presentation.simdWorldPosition

        if position.y < tuning.killPlaneY {
            avatar.activate(at: spawnPoint)
            moveSpeed = 0
            return
        }

        let wasGrounded = isGrounded
        isGrounded = world.hasGround(below: position, within: avatar.halfHeight + 0.15)
        // Falls: a hard landing hurts, a very hard one knocks her down.
        if !isGrounded { fallSpeed = min(fallSpeed, body.velocity.y) }
        if isGrounded && !wasGrounded {
            let impact = -fallSpeed
            fallSpeed = 0
            if impact > 11 {
                let knock: SIMD3<Float>? = impact > 15 ? SIMD3<Float>(0, 1, 0) + focusForward * 2 : nil
                takeDamage((impact - 11) * 7, knock: knock)
                if isIncapacitated { return }
            }
        }
        // Hit by a car (traffic, police, a rolling parked car).
        if damageGrace <= 0, let carVelocity = world.cityLife?.vehicleHitting(position, radius: 0.32) {
            let speed = simd_length(carVelocity)
            damageGrace = 1.2
            takeDamage((speed - 3) * 3.4, knock: carVelocity * 0.85 + SIMD3<Float>(0, 2.4 + speed * 0.12, 0))
            if isIncapacitated { return }
        }

        // Stick input relative to where the camera is looking.
        let move = applyDeadZone(input.move)
        let yaw = cameraRig.yaw
        let cameraForward = SIMD3<Float>(-sin(yaw), 0, -cos(yaw))
        let cameraRight = SIMD3<Float>(cos(yaw), 0, -sin(yaw))
        var wish = cameraRight * move.x + cameraForward * move.y
        let amount = min(simd_length(wish), 1)
        if amount > 0.001 { wish = simd_normalize(wish) }
        isSprinting = input.sprint && amount > 0.1 && !isAiming && !vitals.winded && vitals.stamina > 0

        let velocity = body.velocity
        var horizontal = SIMD3<Float>(velocity.x, 0, velocity.z)
        let actualSpeed = simd_length(horizontal)
        // A wall or a person stopped us: don't keep pushing stored momentum into it.
        if actualSpeed < moveSpeed - 1 { moveSpeed = actualSpeed }

        if isGrounded {
            var targetSpeed = (isSprinting ? tuning.sprintSpeed : tuning.walkSpeed) * amount * (isAiming ? 0.55 : 1)
                * (vitals.winded ? 0.82 : 1)
            var turning: Float = 0
            if amount > 0.05 {
                let wishYaw = atan2(wish.x, wish.z)
                if moveSpeed < 0.5 {
                    moveYaw = wishYaw                                  // set off in any direction
                } else {
                    let delta = shortestAngle(from: moveYaw, to: wishYaw)
                    if abs(delta) > tuning.pivotAngle && moveSpeed > 2.5 {
                        targetSpeed = 0                                // plant the feet, then turn
                    }
                    let fraction = min(moveSpeed / tuning.sprintSpeed, 1)
                    let maxRate = tuning.walkTurnRate + (tuning.sprintTurnRate - tuning.walkTurnRate) * fraction
                    let step = clamp(delta * smoothingFactor(tuning.turnSmoothing, dt), -maxRate * dt ... maxRate * dt)
                    moveYaw = shortestAngle(from: 0, to: moveYaw + step)
                    turning = step / dt
                }
            } else {
                targetSpeed = 0
            }
            let rate: Float
            if targetSpeed > moveSpeed {
                rate = isSprinting ? tuning.sprintAcceleration : tuning.walkAcceleration
            } else {
                rate = moveSpeed > tuning.walkSpeed + 0.5 ? tuning.sprintStopDeceleration : tuning.stopDeceleration
            }
            let previous = moveSpeed
            moveSpeed += clamp(targetSpeed - moveSpeed, -rate * dt ... rate * dt)
            acceleration += ((moveSpeed - previous) / dt - acceleration) * smoothingFactor(10, dt)
            yawRate += (turning - yawRate) * smoothingFactor(10, dt)
            horizontal = SIMD3<Float>(sin(moveYaw), 0, cos(moveYaw)) * moveSpeed
        } else {
            // Airborne: keep the momentum, with a little air control.
            let target = wish * ((isSprinting ? tuning.sprintSpeed : tuning.walkSpeed) * amount)
            if amount > 0.05 { horizontal += (target - horizontal) * smoothingFactor(tuning.airAcceleration, dt) }
            moveSpeed = simd_length(horizontal)
            if moveSpeed > 0.3 { moveYaw = atan2(horizontal.x, horizontal.z) }
            yawRate *= 1 - smoothingFactor(6, dt)
            acceleration *= 1 - smoothingFactor(6, dt)
        }

        var vertical = velocity.y
        if input.jumpPressed && isGrounded && vitals.stamina > 4 {
            vertical = tuning.jumpSpeed
            vitals.spend(7)
        }
        // Hands up while police cuff her (stand still at one or two stars).
        if arrestProgress > 0, meleeTime < 0, amount < 0.1 {
            avatar.action = .handsUp
        } else if avatar.action == .handsUp {
            avatar.action = .none
        }
        body.velocity = SCNVector3(x: horizontal.x, y: vertical, z: horizontal.z)

        if moveSpeed > 0.3 {
            turn(toward: SIMD3<Float>(sin(moveYaw), 0, cos(moveYaw)), deltaTime: dt)
        }

        // Bank into turns (lateral acceleration v·ω; left turns tip left) and lean
        // forward when accelerating / sprinting, back when skidding to a stop.
        let bank = clamp(-yawRate * moveSpeed * tuning.bankPerLateralAccel, -tuning.maxBank ... tuning.maxBank)
        let lean = clamp(acceleration * tuning.leanPerAccel + min(moveSpeed / tuning.sprintSpeed, 1) * tuning.sprintLean,
                         -0.12 ... 0.2)
        avatar.setLean(roll: isGrounded ? bank : 0, pitch: isGrounded ? lean : 0, deltaTime: dt)
        avatar.updateAnimation(groundSpeed: isGrounded ? moveSpeed : 0, isSprinting: isSprinting,
                               isGrounded: isGrounded, deltaTime: dt)
        lookTowardCamera(deltaTime: dt)

        interactTarget = world.vehicles.nearestEnterableVehicle(to: position,
                                                                within: tuning.interactRadius,
                                                                maxSpeedKmh: tuning.maxEnterVehicleSpeedKmh)
        jackTarget = interactTarget == nil ? world.cityLife?.jackableCar(near: position, within: 3.2) : nil
    }

    /// Head (and a little spine) turn toward the camera's view direction.
    private func lookTowardCamera(deltaTime: Float) {
        let yaw = cameraRig.yaw
        let cameraFacing = atan2(-sin(yaw), -cos(yaw))
        avatar.setLook(yaw: shortestAngle(from: heading, to: cameraFacing), deltaTime: deltaTime)
    }

    // MARK: - Combat

    /// Pistol: hold to aim (face the crosshair, walk pace) and fire every 0.3 s.
    /// Knife / fists: tap for a slash / jab (one hit at the swing's peak).
    private func updateCombat(deltaTime dt: Float, input: InputSnapshot) {
        fireCooldown -= dt
        brandishReportCooldown -= dt
        let position = avatar.worldPosition
        let yaw = cameraRig.yaw
        let cameraForward = SIMD3<Float>(-sin(yaw), 0, -cos(yaw))

        // Melee swing in progress.
        if meleeTime >= 0 {
            let length: Float = avatar.action == .slash ? 0.42 : 0.38
            meleeTime += dt
            avatar.actionPhase = min(meleeTime / length, 1)
            if !meleeHitDone && meleeTime > length * 0.42 {
                meleeHitDone = true
                if world.combat.melee(avatar.action == .slash ? .knife : .fist, from: position,
                                      forward: SIMD3<Float>(sin(heading), 0, cos(heading))) {
                    vitals.rewardFocus(4)
                    // Connects: a short jolt and a punch-in; a stab also leans the camera in.
                    cameraRig.shake(avatar.action == .slash ? 0.2 : 0.17, rate: 24)
                    cameraRig.punch(fov: avatar.action == .slash ? -2.6 : -2.0)
                    if avatar.action == .slash { cameraRig.dollyIn(0.45, hold: 0.6) }
                }
            }
            if meleeTime >= length {
                meleeTime = -1
                avatar.action = .none
            }
            return
        }

        switch avatar.weapon {
        case .pistol:
            if input.attackHeld || input.attackPressed || debugAimOnly {
                aimHold = 0.35
            } else {
                aimHold -= dt
            }
            isAiming = aimHold > 0
            guard isAiming else { avatar.aimPitch *= 0.8; return }
            // Face where the camera looks.
            heading += shortestAngle(from: heading, to: atan2(cameraForward.x, cameraForward.z)) * smoothingFactor(14, dt)
            avatar.setHeading(heading)
            let chest = position + SIMD3<Float>(0, 0.55, 0)
            // The reticle is the screen centre: a ray from the camera through it,
            // started level with her so nobody behind her is picked.
            let view = cameraRig.cameraNode.presentation
            let eye = view.simdWorldPosition
            let aimDirection = simd_normalize(view.simdWorldFront)
            let rayStart = eye + aimDirection * max(simd_dot(chest - eye, aimDirection), 0)
            let assisted = world.cityLife?.aimTarget(from: rayStart, direction: aimDirection, maxDistance: 45,
                                                     coneCos: cos(Float.pi * 7 / 180))
            var targetIndex = assisted?.index
            var aimPoint = assisted?.point ?? world.aimRayEnd(from: rayStart, direction: aimDirection, reach: 45)
            var lethal = true
            var weakPoint: VehicleController?
            // Officers on foot, by the same aim assist (whichever is nearer the reticle).
            var officerIndex: Int?
            if let cop = world.police?.officerTarget(from: rayStart, direction: aimDirection, maxDistance: 45,
                                                    coneCos: cos(Float.pi * 7 / 180)) {
                let pedAlignment = assisted.map { simd_dot(simd_normalize($0.point - rayStart), aimDirection) } ?? -1
                if cop.alignment >= pedAlignment {
                    officerIndex = cop.index
                    targetIndex = nil
                    aimPoint = cop.point
                }
            }
            // Focus: the marker nearest the reticle — red (chest) kills, yellow
            // (legs) drops them, a yellow tyre on a cruiser blows it.
            if vitals.isFocusing, let marker = world.focusMarkerNearestReticle() {
                aimPoint = marker.point
                targetIndex = marker.pedestrian
                officerIndex = marker.officer
                lethal = marker.kind == .lethal
                weakPoint = marker.vehicle
            }
            // Gunpoint: whoever the gun is on freezes (hands up or cowering);
            // people nearby back away; held on someone, a witness calls it in.
            if let life = world.cityLife {
                let held = targetIndex ?? life.aimTarget(from: rayStart, direction: aimDirection, maxDistance: 30,
                                                          coneCos: cos(Float.pi * 12 / 180))?.index
                if let held {
                    life.threaten(held, from: position)
                    brandishTime += dt
                    if brandishTime > 2.5, brandishReportCooldown <= 0 {
                        brandishReportCooldown = 25
                        world.combat.report(.assault, at: position, heat: [.face, .weapon])
                    }
                } else {
                    brandishTime = 0
                }
                scareCooldown -= dt
                if scareCooldown <= 0 {
                    scareCooldown = 0.8
                    life.scare(around: position, radius: 11, except: held ?? -1)
                }
            }
            let toAim = aimPoint - chest
            let pitchTarget = atan2(toAim.y, max(simd_length(SIMD2<Float>(toAim.x, toAim.z)), 0.1))
            avatar.aimPitch += (pitchTarget - avatar.aimPitch) * smoothingFactor(12, dt)
            if (input.attackHeld || input.attackPressed), fireCooldown <= 0, reloadTime <= 0 {
                fireCooldown = 0.3
                if magazine == 0 {
                    if spare > 0 { reloadTime = 1.3 }            // dry: reload (or just the click)
                    break
                }
                magazine -= 1
                let muzzle = avatar.rightHandWorldPosition.map { $0 + simd_normalize(toAim) * 0.18 } ?? chest
                world.combat.fire(from: muzzle, toward: aimPoint, target: targetIndex, officer: officerIndex,
                                  shooter: position,
                                  lethal: lethal, physicsWorld: world.scene.physicsWorld)
                if world.combat.hitMarkerTime == 0 { vitals.rewardFocus(lethal ? 5 : 8) }
                if let weakPoint, !weakPoint.isPunctured {
                    weakPoint.puncture()
                    world.combat.markHit(lethal: false)
                    print("[Focus] shot out a tyre")
                }
                avatar.recoil = 1
                cameraRig.addLook(SIMD2<Float>(Float.random(in: -1.5 ... 1.5), -4), sensitivity: tuning.lookSensitivity)
                cameraRig.shake(0.11, rate: 30)
                cameraRig.punch(fov: -0.7)
                if magazine == 0, spare > 0 { reloadTime = 1.3 }
            }
        case .knife, .none:
            isAiming = false
            if input.attackPressed {
                vitals.spend(6)
                avatar.action = avatar.weapon == .knife ? .slash : .punch
                avatar.actionPhase = 0
                meleeTime = 0
                meleeHitDone = false
                // Turn to the nearest person in front, if any, so the swing connects.
                let forward = SIMD3<Float>(sin(heading), 0, cos(heading))
                if let target = world.cityLife?.aimTarget(from: position + SIMD3<Float>(0, 0.4, 0), direction: forward,
                                                          maxDistance: 2.6, coneCos: cos(Float.pi * 75 / 180)) {
                    let to = target.point - position
                    heading = atan2(to.x, to.z)
                    avatar.setHeading(heading)
                }
            }
        }
    }

    private func endAiming() {
        isAiming = false
        aimHold = 0
        avatar.aimPitch = 0
    }

    // MARK: - Carjacking and breaking in

    /// Walk to the driver's door; pull the driver out; take the car.
    private func updateJacking(_ car: Int, elapsed: TimeInterval, atDoor: TimeInterval?, deltaTime: TimeInterval) {
        guard let life = world.cityLife else { state = .onFoot; return }
        let dt = Float(deltaTime)
        let door = life.driverDoor(ofCar: car)
        let pose = life.carPose(car)
        if let atDoor {
            let t = atDoor + deltaTime
            let pullLength: TimeInterval = 1.35
            setHorizontalVelocity(.zero)
            let toCar = pose.position - avatar.worldPosition
            turn(toward: simd_normalize(SIMD3<Float>(toCar.x, 0, toCar.z)), deltaTime: dt)
            avatar.action = .pull
            avatar.actionPhase = Float(t / pullLength)
            // Lean back as the driver comes out.
            avatar.setLean(roll: 0, pitch: t > 0.5 ? -0.12 : 0.05, deltaTime: dt)
            avatar.updateAnimation(groundSpeed: 0, isSprinting: false, isGrounded: true, deltaTime: dt)
            if t > 0.55, !driverEjected {
                driverEjected = true
                life.ejectDriver(fromCar: car, puller: avatar.worldPosition)
                life.panic(around: avatar.worldPosition, radius: 12)
                world.combat.report(.carjack, at: avatar.worldPosition, heat: [.face, .vehicle])
            }
            if t >= pullLength {
                avatar.action = .none
                guard let vehicle = world.claimTrafficCar(car) else { state = .onFoot; return }
                beginBoarding(vehicle, door: door)
            } else {
                state = .jacking(car: car, elapsed: elapsed, atDoor: t)
            }
            return
        }
        // Walking over.
        let position = avatar.worldPosition
        var toDoor = door - position
        toDoor.y = 0
        let distance = simd_length(toDoor)
        if distance < 0.5 || elapsed > tuning.enterTimeout {
            state = .jacking(car: car, elapsed: elapsed, atDoor: 0)
            return
        }
        if elapsed > tuning.enterTimeout + 1 {
            life.cancelJack(car)
            state = .onFoot
            return
        }
        let direction = toDoor / distance
        moveSpeed += (min(tuning.walkSpeed * 1.3, distance * 2.5 + 0.8) - moveSpeed) * smoothingFactor(8, dt)
        setHorizontalVelocity(direction * moveSpeed)
        turn(toward: direction, deltaTime: dt)
        avatar.updateAnimation(groundSpeed: moveSpeed, isSprinting: false, isGrounded: true, deltaTime: dt)
        state = .jacking(car: car, elapsed: elapsed, atDoor: nil)
    }

    /// Walk to the driver's door; slim jim the lock; maybe set the alarm off; get in.
    private func updateBreakingIn(_ vehicle: any Drivable, elapsed: TimeInterval, atDoor: TimeInterval?,
                                  deltaTime: TimeInterval) {
        let dt = Float(deltaTime)
        guard let door = vehicle.doorWorldPositions().first else { beginBoarding(vehicle, door: avatar.worldPosition); return }
        if let atDoor {
            let t = atDoor + deltaTime
            let workLength: TimeInterval = 2.4
            setHorizontalVelocity(.zero)
            let toCar = vehicle.worldPosition - avatar.worldPosition
            turn(toward: simd_normalize(SIMD3<Float>(toCar.x, 0, toCar.z)), deltaTime: dt)
            avatar.action = .slimJim
            avatar.actionPhase = Float(t)
            lockpickProgress = Float(min(t / workLength, 1))
            avatar.setLean(roll: 0, pitch: 0.08, deltaTime: dt)
            avatar.updateAnimation(groundSpeed: 0, isSprinting: false, isGrounded: true, deltaTime: dt)
            if t >= workLength {
                avatar.action = .none
                lockpickProgress = nil
                vehicle.isLocked = false
                let position = avatar.worldPosition
                if Float.random(in: 0 ... 1) < 0.5 || forceAlarm {
                    // The alarm is reported straight away (GTA 6: an alarm is a witness).
                    vehicle.triggerAlarm(duration: 9)
                    world.wanted.crime(.alarm, at: position, heat: [.vehicle], policeSaw: world.police?.seesPlayer ?? false,
                                       witness: nil, cityLife: world.cityLife)
                } else if let witness = world.cityLife?.nearestWitness(to: position, radius: 14) {
                    // Only a close bystander notices a quiet break-in.
                    world.wanted.crime(.breakIn, at: position, heat: [.face, .vehicle], policeSaw: world.police?.seesPlayer ?? false,
                                       witness: witness, cityLife: world.cityLife)
                }
                beginBoarding(vehicle, door: door)
            } else {
                state = .breakingIn(vehicle, elapsed: elapsed, atDoor: t)
            }
            return
        }
        let position = avatar.worldPosition
        var toDoor = door - position
        toDoor.y = 0
        let distance = simd_length(toDoor)
        if distance < 0.45 || elapsed >= tuning.enterTimeout {
            state = .breakingIn(vehicle, elapsed: elapsed, atDoor: 0)
            return
        }
        let direction = toDoor / distance
        moveSpeed += (min(tuning.walkSpeed, distance * 2.5 + 0.6) - moveSpeed) * smoothingFactor(8, dt)
        setHorizontalVelocity(direction * moveSpeed)
        turn(toward: direction, deltaTime: dt)
        avatar.updateAnimation(groundSpeed: moveSpeed, isSprinting: false, isGrounded: true, deltaTime: dt)
        state = .breakingIn(vehicle, elapsed: elapsed, atDoor: nil)
    }

    // MARK: - Getting in

    /// Walk to the door.
    private func updateEntering(_ vehicle: any Drivable, elapsed: TimeInterval, deltaTime: TimeInterval) {
        let dt = Float(deltaTime)
        let position = avatar.node.presentation.simdWorldPosition
        guard let door = vehicle.nearestDoor(to: position) else {
            beginBoarding(vehicle, door: position)
            return
        }

        var toDoor = door - position
        toDoor.y = 0
        let distance = simd_length(toDoor)
        if distance < 0.45 || elapsed >= tuning.enterTimeout {
            beginBoarding(vehicle, door: door)
            return
        }

        let direction = toDoor / distance
        // Ease into the walk and slow down on the last metre.
        moveSpeed += (min(tuning.walkSpeed, distance * 2.5 + 0.6) - moveSpeed) * smoothingFactor(8, dt)
        setHorizontalVelocity(direction * moveSpeed)
        turn(toward: direction, deltaTime: dt)
        avatar.setLean(roll: 0, pitch: 0.03, deltaTime: dt)
        avatar.updateAnimation(groundSpeed: moveSpeed, isSprinting: false, isGrounded: true, deltaTime: dt)
        state = .enteringVehicle(vehicle, elapsed: elapsed)
    }

    /// At the door: physics off, the car takes over the camera framing.
    private func beginBoarding(_ vehicle: any Drivable, door: SIMD3<Float>) {
        let start = avatar.worldPosition
        let center = vehicle.worldPosition
        var inward = center - door
        inward.y = 0
        let length = simd_length(inward)
        inward = length > 0.01 ? inward / length : SIMD3<Float>(0, 0, 1)
        transitionFrom = start
        transitionDoor = SIMD3<Float>(door.x, start.y, door.z)
        transitionTo = transitionDoor + inward * 0.75 - SIMD3<Float>(0, 0.25, 0)
        avatar.beginScriptedMove(at: start, opacity: 1)
        vehicle.input = .neutral
        moveSpeed = 0
        state = .boarding(vehicle, elapsed: 0)
    }

    /// Turn to the car, step to the door, slide into the seat (fading out), then drive.
    private func updateBoarding(_ vehicle: any Drivable, elapsed: TimeInterval, deltaTime: TimeInterval) {
        let dt = Float(deltaTime)
        let t = Float(min(elapsed / tuning.boardingDuration, 1))
        let position: SIMD3<Float>
        if t < 0.35 {
            position = simd_mix(transitionFrom, transitionDoor, SIMD3<Float>(repeating: ease(t / 0.35)))
        } else {
            position = simd_mix(transitionDoor, transitionTo, SIMD3<Float>(repeating: ease((t - 0.35) / 0.65)))
        }
        let opacity = CGFloat(1 - TimeOfDay.smoothstep(0.55, 1, t))
        avatar.setScriptedPosition(position, opacity: opacity)
        turn(toward: vehicle.forwardDirection, deltaTime: dt * 1.6)
        avatar.setLean(roll: 0, pitch: 0, deltaTime: dt)
        avatar.updateAnimation(groundSpeed: t < 0.35 ? 1.2 : 0, isSprinting: false, isGrounded: true, deltaTime: dt)

        if t >= 1 {
            finishEntering(vehicle)
        } else {
            state = .boarding(vehicle, elapsed: elapsed)
        }
    }

    /// Screenshot tour: straight into the driver's seat of `vehicle`.
    func debugBoard(_ vehicle: any Drivable) {
        forceOnFoot()
        finishEntering(vehicle)
    }

    private func finishEntering(_ vehicle: any Drivable) {
        avatar.deactivate()
        vehicle.input = .neutral
        vehicle.isOccupied = true
        isSprinting = false
        state = .driving(vehicle)
    }

    // MARK: - Getting out

    /// Controls leave the car at once; the character appears in the seat and steps out.
    private func beginExit(_ vehicle: any Drivable) {
        vehicle.isOccupied = false
        vehicle.input = .neutral

        let forward = vehicle.forwardDirection
        heading = atan2(forward.x, forward.z)
        moveYaw = heading
        moveSpeed = 0
        avatar.setHeading(heading)

        let exit = vehicle.exitPosition()
        var inward = vehicle.worldPosition - exit
        inward.y = 0
        let length = simd_length(inward)
        inward = length > 0.01 ? inward / length : SIMD3<Float>(1, 0, 0)
        transitionTo = exit
        transitionFrom = exit + inward * 0.9 - SIMD3<Float>(0, 0.25, 0)
        avatar.beginScriptedMove(at: transitionFrom, opacity: 0)
        state = .exitingVehicle(elapsed: 0)
    }

    private func updateExiting(elapsed: TimeInterval, deltaTime: TimeInterval) {
        let dt = Float(deltaTime)
        let t = Float(min(elapsed / tuning.exitDuration, 1))
        let position = simd_mix(transitionFrom, transitionTo, SIMD3<Float>(repeating: ease(t)))
        avatar.setScriptedPosition(position, opacity: CGFloat(TimeOfDay.smoothstep(0, 0.45, t)))
        avatar.setLean(roll: 0, pitch: 0, deltaTime: dt)
        avatar.updateAnimation(groundSpeed: t > 0.3 ? 1.2 : 0, isSprinting: false, isGrounded: true, deltaTime: dt)
        if t >= 1 {
            avatar.activate(at: transitionTo)
            state = .onFoot
        } else {
            state = .exitingVehicle(elapsed: elapsed)
        }
    }

    // MARK: - Helpers

    private func ease(_ t: Float) -> Float {
        let x = clamp(t, 0 ... 1)
        return x * x * (3 - 2 * x)
    }

    /// Sphere sweep from the camera target toward the camera against solid world
    /// geometry and the camera-only volumes (shrubs, palm crowns). Cars and
    /// people are ignored so the driven car never blocks its own camera.
    private static func makeObstructionTest(world: GameWorld, radius: Float) -> (SIMD3<Float>, SIMD3<Float>) -> Float? {
        let probe = SCNPhysicsShape(geometry: SCNSphere(radius: CGFloat(radius)), options: nil)
        let options: [SCNPhysicsWorld.TestOption: Any] = [
            .collisionBitMask: NSNumber(value: PhysicsCategory.cameraObstruction),
            .searchMode: SCNPhysicsWorld.TestSearchMode.all.rawValue
        ]
        return { [weak world] from, to in
            guard let physics = world?.scene.physicsWorld, simd_distance(from, to) > 0.05 else { return nil }
            let contacts = physics.convexSweepTest(with: probe,
                                                   from: SCNMatrix4(Transform3D.translation(from)),
                                                   to: SCNMatrix4(Transform3D.translation(to)),
                                                   options: options)
            var nearest: Float?
            for contact in contacts {
                let fraction = Float(contact.sweepTestFraction)
                if nearest.map({ fraction < $0 }) ?? true { nearest = fraction }
            }
            return nearest
        }
    }

    private func vehicleInput(from input: InputSnapshot) -> VehicleInput {
        var result = VehicleInput()
        result.steering = applyDeadZone(input.move).x
        result.throttle = input.gas ? 1 : 0
        result.brake = input.brake ? 1 : 0
        result.handbrake = input.handbrake
        return result
    }

    private func turn(toward direction: SIMD3<Float>, deltaTime: Float) {
        guard simd_length_squared(direction) > 1e-6 else { return }
        let target = atan2(direction.x, direction.z)
        heading += shortestAngle(from: heading, to: target) * smoothingFactor(tuning.turnSharpness, deltaTime)
        heading = shortestAngle(from: 0, to: heading)
        avatar.setHeading(heading)
    }

    private func setHorizontalVelocity(_ velocity: SIMD3<Float>) {
        guard let body = avatar.node.physicsBody else { return }
        body.velocity = SCNVector3(x: velocity.x, y: body.velocity.y, z: velocity.z)
    }

    /// Radial dead zone, rescaled so output still spans 0 ... 1.
    private func applyDeadZone(_ value: SIMD2<Float>) -> SIMD2<Float> {
        let length = simd_length(value)
        guard length > tuning.stickDeadZone else { return .zero }
        let scaled = (min(length, 1) - tuning.stickDeadZone) / (1 - tuning.stickDeadZone)
        return value / length * scaled
    }
}
