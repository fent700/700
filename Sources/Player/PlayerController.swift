import Foundation
import SceneKit
import simd

/// Tunables for on-foot movement, vehicle interaction and the follow camera.
struct PlayerTuning {
    // Movement (m/s, m/s², 1/s)
    var walkSpeed: Float = 3.2
    var sprintSpeed: Float = 6.5
    var groundAcceleration: Float = 14
    var airAcceleration: Float = 3
    var jumpSpeed: Float = 5.2
    var turnSharpness: Float = 12
    var stickDeadZone: Float = 0.12
    var killPlaneY: Float = -20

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
    /// Radius of the sphere swept from the target to the camera (keeps the near plane out of walls).
    var cameraProbeRadius: Float = 0.25

    // Vehicles
    var interactRadius: Float = 3             // metres from a car door
    var maxEnterVehicleSpeedKmh: Float = 8
    var maxExitSpeedKmh: Float = 25
    var enterTimeout: TimeInterval = 1.0
    var exitLockout: TimeInterval = 0.35
}

/// Everything the human player controls: the on-foot character, the follow
/// camera, and getting in and out of vehicles.
///
/// State machine:
///
///     onFoot ──(Enter, ≤3 m from a door)──▶ enteringVehicle ──(at door / timeout)──▶ driving
///        ▲                                                                              │
///        └────────(lockout elapsed)──── exitingVehicle ◀──────────(Exit, slow enough)───┘
///
/// All methods run on SceneKit's render thread (see `GameLoop`).
final class PlayerController {
    enum State {
        case onFoot
        case enteringVehicle(any Drivable, elapsed: TimeInterval)
        case driving(any Drivable)
        case exitingVehicle(elapsed: TimeInterval)
    }

    private(set) var state: State = .onFoot
    let avatar: PlayerAvatar
    let cameraRig: CameraRig
    var tuning: PlayerTuning

    private let world: GameWorld
    private let spawnPoint: SIMD3<Float>
    /// Facing angle about +Y. π faces -Z (toward the test block at spawn).
    private var heading: Float = Float.pi
    private var interactTarget: (any Drivable)?
    private var isGrounded = false
    private var isSprinting = false

    init(world: GameWorld, spawnPoint: SIMD3<Float>, character: CharacterAsset? = nil) {
        let tuning = PlayerTuning()
        self.tuning = tuning
        self.world = world
        self.spawnPoint = spawnPoint
        self.avatar = PlayerAvatar()
        self.cameraRig = CameraRig(focusPoint: spawnPoint + SIMD3<Float>(0, tuning.footCameraHeight, 0),
                                   distance: tuning.footCameraDistance)

        if let character {
            avatar.attach(character)
        }
        cameraRig.obstructionTest = PlayerController.makeObstructionTest(world: world, radius: tuning.cameraProbeRadius)
        avatar.node.simdPosition = spawnPoint
        avatar.setHeading(heading)
        world.scene.rootNode.addChildNode(avatar.node)
        world.scene.rootNode.addChildNode(cameraRig.rootNode)
    }

    // MARK: - HUD-facing state

    var controlMode: ControlMode {
        if case .driving = state { return .driving }
        return .onFoot
    }

    /// Label for the context button, or nil when it should be hidden.
    var interactPrompt: String? {
        switch state {
        case .onFoot:
            return interactTarget == nil ? nil : "Enter"
        case .driving(let vehicle):
            return abs(vehicle.speedKmh) <= tuning.maxExitSpeedKmh ? "Exit" : nil
        case .enteringVehicle, .exitingVehicle:
            return nil
        }
    }

    /// Where the player is: the car while driving, otherwise the character.
    var focusPosition: SIMD3<Float> {
        if case .driving(let vehicle) = state { return vehicle.worldPosition }
        return avatar.node.presentation.simdWorldPosition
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

    func update(deltaTime: TimeInterval, input: InputSnapshot) {
        cameraRig.addLook(input.look, sensitivity: tuning.lookSensitivity)

        switch state {
        case .onFoot:
            updateOnFoot(deltaTime: deltaTime, input: input)
            if input.interactPressed, let vehicle = interactTarget {
                interactTarget = nil
                state = .enteringVehicle(vehicle, elapsed: 0)
            }

        case .enteringVehicle(let vehicle, let elapsed):
            updateEntering(vehicle, elapsed: elapsed + deltaTime, deltaTime: deltaTime)

        case .driving(let vehicle):
            vehicle.input = vehicleInput(from: input)
            if input.interactPressed, abs(vehicle.speedKmh) <= tuning.maxExitSpeedKmh {
                exitVehicle(vehicle)
            }

        case .exitingVehicle(let elapsed):
            let total = elapsed + deltaTime
            setHorizontalVelocity(.zero)
            avatar.updateAnimation(groundSpeed: 0, isSprinting: false, isGrounded: true, deltaTime: Float(deltaTime))
            state = total >= tuning.exitLockout ? .onFoot : .exitingVehicle(elapsed: total)
        }
    }

    // MARK: - Camera (after physics, so it tracks this frame's positions)

    func updateCamera(deltaTime: TimeInterval) {
        let dt = Float(deltaTime)
        switch state {
        case .driving(let vehicle):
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
            cameraRig.update(deltaTime: dt,
                             target: vehicle.worldPosition + SIMD3<Float>(0, tuning.driveCameraHeight, 0),
                             distance: tuning.driveCameraDistance,
                             alignYaw: behindCar,
                             alignSmoothTime: smoothTime,
                             alignPitch: tuning.driveCameraPitch,
                             fovBoost: speedFraction)
        case .onFoot, .enteringVehicle, .exitingVehicle:
            let position = avatar.node.presentation.simdWorldPosition
            cameraRig.autoAlignDelay = 1.2
            cameraRig.update(deltaTime: dt,
                             target: position + SIMD3<Float>(0, tuning.footCameraHeight, 0),
                             distance: tuning.footCameraDistance,
                             alignYaw: nil,
                             fovBoost: isSprinting ? tuning.sprintFOVBoost : 0)
        }
    }

    // MARK: - On foot

    private func updateOnFoot(deltaTime: TimeInterval, input: InputSnapshot) {
        guard let body = avatar.node.physicsBody else { return }
        let dt = Float(deltaTime)
        let position = avatar.node.presentation.simdWorldPosition

        if position.y < tuning.killPlaneY {
            avatar.activate(at: spawnPoint)
            return
        }

        isGrounded = world.hasGround(below: position, within: avatar.halfHeight + 0.15)

        // Stick input relative to where the camera is looking.
        let move = applyDeadZone(input.move)
        let yaw = cameraRig.yaw
        let cameraForward = SIMD3<Float>(-sin(yaw), 0, -cos(yaw))
        let cameraRight = SIMD3<Float>(cos(yaw), 0, -sin(yaw))
        var wishDirection = cameraRight * move.x + cameraForward * move.y
        let amount = min(simd_length(wishDirection), 1)
        if amount > 0.001 { wishDirection = simd_normalize(wishDirection) }

        isSprinting = input.sprint && amount > 0.1
        let targetSpeed = (isSprinting ? tuning.sprintSpeed : tuning.walkSpeed) * amount
        let targetVelocity = wishDirection * targetSpeed

        let velocity = body.velocity
        var horizontal = SIMD3<Float>(velocity.x, 0, velocity.z)
        let acceleration = isGrounded ? tuning.groundAcceleration : tuning.airAcceleration
        horizontal += (targetVelocity - horizontal) * smoothingFactor(acceleration, dt)

        var vertical = velocity.y
        if input.jumpPressed && isGrounded {
            vertical = tuning.jumpSpeed
        }
        body.velocity = SCNVector3(x: horizontal.x, y: vertical, z: horizontal.z)

        let groundSpeed = simd_length(horizontal)
        if groundSpeed > 0.3 {
            turn(toward: horizontal, deltaTime: dt)
        }
        avatar.updateAnimation(groundSpeed: groundSpeed, isSprinting: isSprinting,
                               isGrounded: isGrounded, deltaTime: dt)

        interactTarget = world.vehicles.nearestEnterableVehicle(to: position,
                                                                within: tuning.interactRadius,
                                                                maxSpeedKmh: tuning.maxEnterVehicleSpeedKmh)
    }

    // MARK: - Entering / exiting

    private func updateEntering(_ vehicle: any Drivable, elapsed: TimeInterval, deltaTime: TimeInterval) {
        let position = avatar.node.presentation.simdWorldPosition
        guard let door = vehicle.nearestDoor(to: position) else {
            finishEntering(vehicle)
            return
        }

        var toDoor = door - position
        toDoor.y = 0
        let distance = simd_length(toDoor)
        if distance < 0.4 || elapsed >= tuning.enterTimeout {
            finishEntering(vehicle)
            return
        }

        let direction = toDoor / distance
        setHorizontalVelocity(direction * tuning.walkSpeed)
        turn(toward: direction, deltaTime: Float(deltaTime))
        avatar.updateAnimation(groundSpeed: tuning.walkSpeed, isSprinting: false,
                               isGrounded: true, deltaTime: Float(deltaTime))
        state = .enteringVehicle(vehicle, elapsed: elapsed)
    }

    private func finishEntering(_ vehicle: any Drivable) {
        avatar.deactivate()
        vehicle.input = .neutral
        vehicle.isOccupied = true
        isSprinting = false
        state = .driving(vehicle)
    }

    private func exitVehicle(_ vehicle: any Drivable) {
        vehicle.isOccupied = false
        vehicle.input = .neutral

        let forward = vehicle.forwardDirection
        heading = atan2(forward.x, forward.z)
        avatar.setHeading(heading)
        avatar.activate(at: vehicle.exitPosition())
        state = .exitingVehicle(elapsed: 0)
    }

    // MARK: - Helpers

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
        let target = atan2(direction.x, direction.z)
        heading += shortestAngle(from: heading, to: target) * smoothingFactor(tuning.turnSharpness, deltaTime)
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
