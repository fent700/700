import Foundation
import SceneKit
import UIKit
import simd

/// Arcade-sim car built on `SCNPhysicsVehicle`.
///
/// - 4 raycast wheels with suspension; front wheels steer, rear wheels drive (RWD).
/// - Steering angle is lerped toward the target and reduced at speed.
/// - Throttle accelerates; Brake slows down, then reverses once (nearly) stopped.
/// - Handbrake locks the rear wheels, lowers rear grip and adds yaw assist → drifts.
///   Rear grip moves toward its target at `gripLossRate` / `gripRecoveryRate`
///   instead of switching instantly, and sliding on the throttle (slip > 11°)
///   holds a little less grip, so slides start, hold and recover smoothly.
/// - Speed-sensitive steering: less lock and a slower steering rate at speed,
///   more yaw damping at speed so the car settles instead of twitching.
/// - Body motion: the body shell rolls in corners, dives under braking and
///   squats on hard acceleration, on a spring-damper driven by the measured
///   acceleration (`bodyRollPerG`, `bodyPitchPerG`). Cosmetic, so it's stable;
///   the wheels stay planted.
/// - Rights itself if left upside down.
///
/// The body is modelled facing +Z. SceneKit doesn't document which way positive
/// engine force or steering angle points, so the controller checks both against
/// the chassis's actual motion during the first seconds of driving and flips its
/// sign multipliers if needed (`driveSign`, `steerSign`). If you already know
/// your SDK's convention, set the defaults and mark them calibrated.
final class VehicleController: Drivable {
    let spec: VehicleSpec
    let node: SCNNode
    let physicsVehicle: SCNPhysicsVehicle

    var input = VehicleInput()
    var isOccupied = false
    var isLocked = true
    /// A VCPD cruiser from the police pool (always "occupied" by its crew).
    var isPolice = false
    /// Ran over a police spike strip: little drive, a wobble, a speed cap.
    private(set) var isPunctured = false
    private var punctureClock: Float = 0

    func puncture() { isPunctured = true }
    func repairTyres() { isPunctured = false }
    private var alarmTime: Float = 0
    private var alarmClock: Float = 0
    private var alarmLights: SCNNode?
    private var sirenOn = false
    private var sirenClock: Float = 0
    private var sirenBar: (node: SCNNode, red: SCNNode, blue: SCNNode)?
    private(set) var speedKmh: Float = 0
    /// Chassis-origin height that puts the wheels just above flat ground.
    let spawnHeight: Float

    private static let localForward = SIMD3<Float>(0, 0, 1)
    private static let frontWheels = [0, 1]
    private static let rearWheels = [2, 3]

    private let doorLocalPositions: [SIMD3<Float>]
    private var steeringAngle: Float = 0
    private var isDrifting = false
    private var flippedTime: Float = 0
    /// On its roof or side and stopped: it won't drive again until something
    /// rolls it back onto its wheels. The player has to get out.
    private(set) var isFlipped = false
    /// Soft contact shadow under the chassis (hidden when it's on its roof / side).
    private lazy var contactShadow = ContactShadow.make(width: spec.bodySize.x * 1.2, length: spec.bodySize.z * 1.1)
    private var rearGrip: Float = 0

    // Body motion.
    /// Pivot (at axle height) the body shell rotates around.
    private let bodyPivot: SCNNode
    private var lastVelocity = SIMD3<Float>(repeating: 0)
    private var smoothedAcceleration = SIMD3<Float>(repeating: 0)
    private var roll: Float = 0
    private var rollVelocity: Float = 0
    private var pitch: Float = 0
    private var pitchVelocity: Float = 0
    /// Side-slip angle of the chassis (radians, + when sliding toward its left).
    private(set) var slipAngle: Float = 0

    // Self-calibration of SceneKit's sign conventions.
    private var driveSign: Float = 1
    private var steerSign: Float = 1
    private var driveCalibrated = false
    private var steerCalibrated = false
    private var driveMismatchTime: Float = 0
    private var steerMismatchTime: Float = 0

    /// - Parameter model: loaded car model (chassis + 4 wheels). When present, the
    ///   collision box, wheel positions and wheel radius come from the model;
    ///   otherwise a box-car placeholder is built from `spec`.
    init(spec baseSpec: VehicleSpec, model: VehicleModelAsset? = nil) {
        var spec = baseSpec
        let usableModel = model
        if let model = usableModel {
            spec.bodySize = model.bodyExtents
            if model.wheels.count == 4 {
                spec.wheelRadius = model.wheelRadius
            }
        }

        // Wheel centres (chassis space). Front = +Z, left = +X.
        let wheelCenters: [SIMD3<Float>]
        let wheelMeshes: [SCNNode]?
        if let model = usableModel, model.wheels.count == 4 {
            wheelCenters = model.wheels.map { $0.center }
            wheelMeshes = model.wheels.map { $0.mesh.clone() }
        } else {
            let x = spec.wheelTrackHalfWidth
            let y = spec.wheelConnectionHeight - spec.suspensionRestLength
            let z = spec.axleOffset
            wheelCenters = [SIMD3<Float>(x, y, z), SIMD3<Float>(-x, y, z),
                            SIMD3<Float>(x, y, -z), SIMD3<Float>(-x, y, -z)]
            wheelMeshes = nil
        }

        let chassis = SCNNode()
        chassis.name = "Vehicle.\(spec.displayName)"
        // The body shell hangs from a pivot at axle height so it can roll / pitch
        // independently of the wheels.
        let pivotHeight = wheelCenters.map { $0.y }.min() ?? -0.3
        let pivot = SCNNode()
        pivot.name = "BodyMotion"
        pivot.simdPosition = SIMD3<Float>(0, pivotHeight, 0)
        let shell = SCNNode()
        shell.simdPosition = SIMD3<Float>(0, -pivotHeight, 0)
        pivot.addChildNode(shell)
        chassis.addChildNode(pivot)
        if let model = usableModel {
            shell.addChildNode(model.body.clone())
        } else {
            VehicleController.buildPlaceholderBody(on: shell, spec: spec)
        }
        let wheels = VehicleController.buildWheels(on: chassis, spec: spec, centers: wheelCenters, meshes: wheelMeshes)
        let body = VehicleController.makeChassisBody(spec: spec)
        chassis.physicsBody = body

        self.spec = spec
        self.node = chassis
        self.bodyPivot = pivot
        self.rearGrip = spec.gripFrictionSlip
        self.physicsVehicle = SCNPhysicsVehicle(chassisBody: body, wheels: wheels)

        // Doors sit 0.4 m outside each side, slightly ahead of centre.
        // Facing +Z, the left (driver's) side is +X.
        let doorX = spec.bodySize.x / 2 + 0.4
        self.doorLocalPositions = [SIMD3<Float>(doorX, 0, 0.3), SIMD3<Float>(-doorX, 0, 0.3)]

        // Lowest wheel bottom below the chassis origin, plus a small drop.
        let lowestCenter = wheelCenters.map { $0.y }.min() ?? -0.35
        self.spawnHeight = -(lowestCenter - spec.wheelRadius) + 0.3
        // Soft contact shadow on the road under the chassis (just above the tyre patch).
        let ground = lowestCenter - spec.wheelRadius
        node.addChildNode(contactShadow)
        contactShadow.simdPosition.y = ground + 0.07
        LightCategory.markNightLit(node)
    }

    // MARK: - Drivable

    var worldPosition: SIMD3<Float> {
        node.presentation.simdWorldPosition
    }

    var forwardDirection: SIMD3<Float> {
        var forward = node.presentation.simdConvertVector(VehicleController.localForward, to: nil)
        forward.y = 0
        let length = simd_length(forward)
        return length > 0.001 ? forward / length : SIMD3<Float>(0, 0, 1)
    }

    var velocity: SIMD3<Float> {
        guard let v = node.physicsBody?.velocity else { return .zero }
        return SIMD3<Float>(v.x, v.y, v.z)
    }

    func applyImpulse(_ impulse: SIMD3<Float>) {
        guard let body = node.physicsBody, simd_length_squared(impulse) > 1e-6 else { return }
        body.applyForce(SCNVector3(x: impulse.x, y: impulse.y, z: impulse.z), asImpulse: true)
    }

    func doorWorldPositions() -> [SIMD3<Float>] {
        let presentation = node.presentation
        return doorLocalPositions.map { presentation.simdConvertPosition($0, to: nil) }
    }

    func exitPosition() -> SIMD3<Float> {
        if isFlipped || node.presentation.simdWorldTransform.columns.1.y < 0.5 {
            // Crawl out on the driver's side, clear of the wreck.
            let forward = forwardDirection
            let side = SIMD3<Float>(forward.z, 0, -forward.x)
            var position = worldPosition + side * (spec.bodySize.x / 2 + 1.0)
            position.y = 1.0
            return position
        }
        var position = doorWorldPositions()[0]          // driver's door
        position.y = max(position.y + 0.3, 1.0)         // capsule centre above the ground
        return position
    }

    // MARK: - Update (render thread, before physics)

    func triggerAlarm(duration: Float) {
        alarmTime = max(alarmTime, duration)
        if alarmLights == nil {
            // Four amber corner lamps plus one small light that pulses with them.
            let lamps = SCNNode()
            lamps.name = "alarm"
            let amber = SCNMaterial()
            amber.lightingModel = .constant
            amber.diffuse.contents = UIColor(red: 1, green: 0.55, blue: 0.05, alpha: 1)
            amber.emission.contents = UIColor(red: 1, green: 0.55, blue: 0.05, alpha: 1)
            let size = spec.bodySize
            for (x, z) in [(Float(1), Float(1)), (-1, 1), (1, -1), (-1, -1)] {
                let lamp = SCNNode(geometry: SCNSphere(radius: 0.07))
                lamp.geometry?.firstMaterial = amber
                lamp.simdPosition = SIMD3<Float>(x * (size.x / 2 - 0.1), size.y * 0.55, z * (size.z / 2 - 0.05))
                lamp.castsShadow = false
                lamps.addChildNode(lamp)
            }
            amber.emission.intensity = 3          // emissive only: bloom does the glow
            lamps.isHidden = true
            node.addChildNode(lamps)
            alarmLights = lamps
        }
    }

    func setSiren(_ on: Bool) {
        sirenOn = on
        if on, sirenBar == nil {
            let bar = SCNNode()
            bar.name = "siren"
            func lamp(_ color: UIColor, x: Float) -> SCNNode {
                let material = SCNMaterial()
                material.lightingModel = .constant
                material.diffuse.contents = color
                material.emission.contents = color
                material.emission.intensity = 4
                let lens = SCNNode(geometry: SCNBox(width: 0.42, height: 0.09, length: 0.16, chamferRadius: 0.03))
                lens.geometry?.firstMaterial = material
                lens.simdPosition = SIMD3<Float>(x, 0, 0)
                lens.castsShadow = false
                bar.addChildNode(lens)
                return lens
            }
            // Emissive only (no SCNLight: switching lights on and off makes SceneKit
            // recompile every lit material nearby). Bloom and the puddle
            // reflections carry the colour.
            let red = lamp(UIColor(red: 1, green: 0.05, blue: 0.08, alpha: 1), x: 0.24)
            let blue = lamp(UIColor(red: 0.1, green: 0.25, blue: 1, alpha: 1), x: -0.24)
            let size = spec.bodySize
            bar.simdPosition = SIMD3<Float>(0, size.y + 0.95, -0.1)
            node.addChildNode(bar)
            sirenBar = (bar, red, blue)
        }
        sirenBar?.node.isHidden = !on
    }

    /// Alarm hazards and the police light bar.
    private func updateLights(_ dt: Float) {
        if let lamps = alarmLights {
            if alarmTime > 0 {
                alarmTime -= dt
                alarmClock += dt
                let on = alarmTime > 0 && alarmClock.truncatingRemainder(dividingBy: 0.7) < 0.35
                if lamps.isHidden == on { lamps.isHidden = !on }
            } else if !lamps.isHidden {
                lamps.isHidden = true
            }
        }
        if sirenOn, let bar = sirenBar {
            sirenClock += dt
            // Red / blue alternate in double flashes.
            let cycle = sirenClock.truncatingRemainder(dividingBy: 0.6)
            let redOn = cycle < 0.3 && cycle.truncatingRemainder(dividingBy: 0.15) < 0.09
            let blueOn = cycle >= 0.3 && cycle.truncatingRemainder(dividingBy: 0.15) < 0.09
            if bar.red.isHidden == redOn { bar.red.isHidden = !redOn }
            if bar.blue.isHidden == blueOn { bar.blue.isHidden = !blueOn }
        }
    }

    func update(deltaTime: TimeInterval) {
        let dt = Float(deltaTime)
        updateLights(dt)
        if isPunctured {
            // Shredded tyres: weak drive, capped speed, the wheel fights you.
            punctureClock += dt
            let speedFactor = min(abs(speedKmh) / 60, 1)
            input.throttle *= abs(speedKmh) > 55 ? 0 : 0.42
            input.steering = max(min(input.steering + sin(punctureClock * 6.5) * 0.22 * speedFactor, 1), -1)
        }
        guard dt > 0, let body = node.physicsBody else { return }

        let presentation = node.presentation
        let forward = presentation.simdConvertVector(VehicleController.localForward, to: nil)
        let velocity = body.velocity
        let forwardSpeed = simd_dot(SIMD3<Float>(velocity.x, velocity.y, velocity.z), forward)   // m/s
        speedKmh = forwardSpeed * 3.6

        let world = SIMD3<Float>(velocity.x, velocity.y, velocity.z)
        let flat = SIMD3<Float>(world.x, 0, world.z)
        let flatSpeed = simd_length(flat)
        let left = presentation.simdConvertVector(SIMD3<Float>(1, 0, 0), to: nil)
        if flatSpeed > 4 {
            slipAngle = atan2(simd_dot(flat, left), max(simd_dot(flat, forward), 0.1))
        } else {
            slipAngle = 0
        }

        let control = isOccupied ? input : VehicleInput.neutral
        updateSteering(control: control, forwardSpeed: forwardSpeed, body: body, dt: dt)
        updateDrive(control: control, forwardSpeed: forwardSpeed, dt: dt)
        updateHandbrake(control: control, forwardSpeed: forwardSpeed, body: body, dt: dt)
        updateBodyMotion(velocity: world, forward: forward, left: left, dt: dt)
        stabilizeRoll(body: body, forward: forward, right: left, dt: dt)
        recoverIfFlipped(presentation: presentation, forwardSpeed: forwardSpeed, body: body, dt: dt)
    }

    /// Mild anti-roll: between ~12° and ~33° of roll (kerbs, side swipes) a
    /// torque about the car's own forward axis helps it settle back, so normal
    /// driving stays planted. Past that it lets go: a hard enough hit, a ramp or
    /// a PIT at speed rolls the car over, and it stays over (no auto-righting).
    private func stabilizeRoll(body: SCNPhysicsBody, forward: SIMD3<Float>, right: SIMD3<Float>, dt: Float) {
        let rollSine = right.y                              // + = right side up
        guard abs(rollSine) < 0.55 else { return }
        let av = body.angularVelocity
        let spin = SIMD3<Float>(av.x, av.y, av.z) * av.w
        let rollRate = simd_dot(spin, forward)
        // A fast roll is a real rollover in progress: don't catch it.
        guard abs(rollRate) < 3.2 else { return }
        let excess = max(abs(rollSine) - 0.2, 0) * (rollSine >= 0 ? 1 : -1)
        guard excess != 0 || abs(rollRate) > 0.8 else { return }
        let mass = Float(body.mass)
        let magnitude = -(excess * mass * 7 + rollRate * mass * 0.45)
        guard abs(magnitude) > 1 else { return }
        let axis = forward * (magnitude >= 0 ? 1 : -1)
        body.applyTorque(SCNVector4(x: axis.x, y: axis.y, z: axis.z, w: abs(magnitude)), asImpulse: false)
    }

    // MARK: - Body motion

    private func updateBodyMotion(velocity: SIMD3<Float>, forward: SIMD3<Float>, left: SIMD3<Float>, dt: Float) {
        let acceleration = (velocity - lastVelocity) / max(dt, 1.0 / 120)
        lastVelocity = velocity
        // Physics acceleration is noisy frame to frame; filter it and cap spikes (kerbs, impacts).
        let capped = simd_clamp(acceleration, SIMD3<Float>(repeating: -25), SIMD3<Float>(repeating: 25))
        smoothedAcceleration += (capped - smoothedAcceleration) * smoothingFactor(9, dt)
        let g: Float = 9.81
        let lateral = simd_dot(smoothedAcceleration, left) / g          // + turning left
        let longitudinal = simd_dot(smoothedAcceleration, forward) / g  // + accelerating
        // Positive roll raises the left (+X) side: turning left rolls the body out to the right.
        let rollTarget = clamp(lateral * spec.bodyRollPerG, -spec.bodyRollPerG * 1.6 ... spec.bodyRollPerG * 1.6)
        // Positive pitch lowers the nose: braking dives, accelerating squats.
        let pitchTarget = clamp(-longitudinal * spec.bodyPitchPerG,
                                -spec.bodyPitchPerG * 1.5 ... spec.bodyPitchPerG * 1.5)
        let omega = 2 * Float.pi * spec.bodySpringHz
        let damping = 2 * spec.bodyDamping * omega
        rollVelocity += (omega * omega * (rollTarget - roll) - damping * rollVelocity) * dt
        roll += rollVelocity * dt
        pitchVelocity += (omega * omega * (pitchTarget - pitch) - damping * pitchVelocity) * dt
        pitch += pitchVelocity * dt
        bodyPivot.simdOrientation = simd_quatf(angle: pitch, axis: SIMD3<Float>(1, 0, 0))
            * simd_quatf(angle: roll, axis: SIMD3<Float>(0, 0, 1))
    }

    // MARK: - Steering

    private func updateSteering(control: VehicleInput, forwardSpeed: Float, body: SCNPhysicsBody, dt: Float) {
        let speedFraction = min(abs(forwardSpeed * 3.6) / max(spec.topSpeedKmh, 1), 1)
        // Sliding: allow full lock so you can catch it with opposite lock.
        let sliding = abs(slipAngle) > 0.25
        let limit = sliding ? spec.maxSteeringAngle
            : spec.maxSteeringAngle * (1 - (1 - spec.highSpeedSteeringScale) * speedFraction)
        let target = clamp(control.steering, -1 ... 1) * limit
        // Slower steering rate at speed: no twitchy lane changes on the highway.
        let rate = spec.steeringLerpRate * (1 - 0.45 * speedFraction)
        steeringAngle += (target - steeringAngle) * smoothingFactor(rate, dt)
        // More yaw damping as speed builds (not while drifting).
        body.angularDamping = CGFloat(isDrifting ? 0.25 : 0.35 + 0.3 * speedFraction)

        for index in VehicleController.frontWheels {
            physicsVehicle.setSteeringAngle(CGFloat(steeringAngle * steerSign), forWheelAt: index)
        }

        // Calibration: steering right while rolling forward must yaw the car
        // clockwise seen from above (negative rotation about +Y).
        guard !steerCalibrated, !control.handbrake,
              abs(steeringAngle) > 0.15, abs(forwardSpeed) > 3 else { return }
        let angular = body.angularVelocity
        let yawRate = angular.y * angular.w
        guard abs(yawRate) > 0.15 else { return }
        let expected = -signum(steeringAngle) * signum(forwardSpeed)
        if signum(yawRate) == expected {
            steerCalibrated = true
        } else {
            steerMismatchTime += dt
            if steerMismatchTime > 0.2 {
                steerSign = -steerSign
                steerCalibrated = true
            }
        }
    }

    // MARK: - Engine & brakes

    private func updateDrive(control: VehicleInput, forwardSpeed: Float, dt: Float) {
        let speed = forwardSpeed * 3.6
        var engine: Float = 0       // positive pushes toward the car's visual front (+Z)
        var braking: Float = 0

        if !isOccupied {
            braking = spec.parkedBrakingForce
        } else if !driveCalibrated {
            // Until the sign is known, gas = forward and brake = reverse, no speed logic.
            if control.throttle > 0 {
                engine = spec.maxEngineForce * control.throttle
            } else if control.brake > 0 {
                engine = -spec.maxReverseForce * control.brake
            }
            calibrateDrive(commandedEngine: engine, forwardSpeed: forwardSpeed, dt: dt)
        } else {
            if control.throttle > 0 {
                if speed < -2 {
                    braking = spec.maxBrakingForce * control.throttle            // rolling backwards: stop first
                } else if speed < spec.topSpeedKmh {
                    engine = spec.maxEngineForce * control.throttle
                }
            }
            if control.brake > 0 {
                if speed > 2 {
                    braking = max(braking, spec.maxBrakingForce * control.brake)
                } else if speed > -spec.reverseTopSpeedKmh {
                    engine = -spec.maxReverseForce * control.brake               // reverse
                }
            }
            if control.throttle == 0 && control.brake == 0 {
                braking = spec.coastBrakingForce
            }
        }

        for index in VehicleController.rearWheels {
            physicsVehicle.applyEngineForce(CGFloat(engine * driveSign), forWheelAt: index)
        }
        for index in 0..<physicsVehicle.wheels.count {
            physicsVehicle.applyBrakingForce(CGFloat(braking), forWheelAt: index)
        }
    }

    private func calibrateDrive(commandedEngine: Float, forwardSpeed: Float, dt: Float) {
        guard commandedEngine != 0, abs(forwardSpeed) > 0.8 else { return }
        if signum(forwardSpeed) == signum(commandedEngine) {
            driveCalibrated = true
        } else {
            driveMismatchTime += dt
            if driveMismatchTime > 0.2 {
                driveSign = -driveSign
                driveCalibrated = true
            }
        }
    }

    // MARK: - Handbrake drift

    private func updateHandbrake(control: VehicleInput, forwardSpeed: Float, body: SCNPhysicsBody, dt: Float) {
        let wantsDrift = isOccupied && control.handbrake
        isDrifting = wantsDrift
        // Rear grip eases toward its target instead of snapping: slides build and recover smoothly.
        var target = wantsDrift ? spec.driftFrictionSlip : spec.gripFrictionSlip
        if isOccupied, abs(slipAngle) > 0.2, control.throttle > 0.5 {
            target *= spec.slideGripScale                       // throttle holds the slide
        }
        let rate = target < rearGrip ? spec.gripLossRate : spec.gripRecoveryRate
        rearGrip += (target - rearGrip) * smoothingFactor(rate, dt)
        for index in VehicleController.rearWheels {
            physicsVehicle.wheels[index].frictionSlip = CGFloat(rearGrip)
        }
        guard wantsDrift else { return }

        for index in VehicleController.rearWheels {
            physicsVehicle.applyBrakingForce(CGFloat(spec.handbrakeForce), forWheelAt: index)
        }

        // Yaw assist: rotate toward the steering direction, scaled by speed.
        let speedFactor = min(abs(forwardSpeed) / 15, 1)
        let torque = -control.steering * signum(forwardSpeed) * spec.driftYawTorque * speedFactor
        if abs(torque) > 1 {
            body.applyTorque(SCNVector4(x: 0, y: signum(torque), z: 0, w: abs(torque)), asImpulse: false)
        }
    }

    // MARK: - Rollovers

    /// No auto-righting any more: a car on its roof or side stays there.
    private func recoverIfFlipped(presentation: SCNNode, forwardSpeed: Float, body: SCNPhysicsBody, dt: Float) {
        let up = presentation.simdConvertVector(SIMD3<Float>(0, 1, 0), to: nil)
        let speed = simd_length(SIMD3<Float>(body.velocity))
        if up.y < 0.35 && speed < 4 {
            flippedTime += dt
        } else if up.y > 0.6 {
            flippedTime = 0
        }
        let flipped = flippedTime > 0.8
        if flipped != isFlipped {
            isFlipped = flipped
            if flipped { input = .neutral }
        }
        let tipped = up.y < 0.7
        if contactShadow.isHidden != tipped { contactShadow.isHidden = tipped }
    }

    /// Screenshot tour: rolled onto its roof where it stands.
    func debugRollOver() {
        let position = node.presentation.simdWorldPosition
        let facing = forwardDirection
        node.simdPosition = position + SIMD3<Float>(0, 1.6, 0)
        node.simdOrientation = simd_quatf(angle: Float.pi * 0.97, axis: facing)
            * simd_quatf(angle: atan2(facing.x, facing.z), axis: SIMD3<Float>(0, 1, 0))
        node.physicsBody?.velocity = SCNVector3Zero
        node.physicsBody?.angularVelocity = SCNVector4Zero
        node.physicsBody?.resetTransform()
    }

    /// Put back on its wheels (respawn, reuse from a pool).
    func clearFlip() {
        flippedTime = 0
        isFlipped = false
    }

    // MARK: - Construction

    private static func makeChassisBody(spec: VehicleSpec) -> SCNPhysicsBody {
        let body = SCNPhysicsBody(type: .dynamic, shape: chassisShape(size: spec.bodySize))
        body.mass = spec.mass
        // Low friction + some restitution: scraping a wall or clipping a pole
        // deflects the car along the surface instead of gluing it to a dead stop.
        // (Bullet multiplies both values with the other body's.)
        body.friction = 0.15
        body.restitution = 0.3
        body.rollingFriction = 0
        body.damping = 0.05
        body.angularDamping = 0.35
        body.allowsResting = false
        body.centerOfMassOffset = SCNVector3(x: spec.centerOfMassOffset.x,
                                             y: spec.centerOfMassOffset.y,
                                             z: spec.centerOfMassOffset.z)
        body.categoryBitMask = PhysicsCategory.vehicle
        body.collisionBitMask = PhysicsCategory.all
        return body
    }

    /// Convex hull of a chamfered box: rounded corners glance off poles and
    /// wall corners instead of catching on them like a sharp box does.
    static func chassisShape(size: SIMD3<Float>) -> SCNPhysicsShape {
        let chamfer = CGFloat(min(0.28, min(size.x, size.y) * 0.3))
        let box = SCNBox(width: CGFloat(size.x), height: CGFloat(size.y), length: CGFloat(size.z),
                         chamferRadius: chamfer)
        box.chamferSegmentCount = 2
        return SCNPhysicsShape(geometry: box,
                               options: [.type: SCNPhysicsShape.ShapeType.convexHull.rawValue])
    }

    /// Box-car visuals: lower body, cabin, headlights (+Z front) and taillights.
    private static func buildPlaceholderBody(on chassis: SCNNode, spec: VehicleSpec) {
        let size = spec.bodySize
        let paint = UIColor(red: CGFloat(spec.paintColor.x), green: CGFloat(spec.paintColor.y),
                            blue: CGFloat(spec.paintColor.z), alpha: 1)

        let lower = SCNNode(geometry: SCNBox(width: CGFloat(size.x), height: CGFloat(size.y),
                                             length: CGFloat(size.z), chamferRadius: 0.12))
        lower.geometry?.firstMaterial = WorldBuilder.pbrMaterial(paint, roughness: 0.35, metalness: 0.4)
        lower.castsShadow = true
        chassis.addChildNode(lower)

        let cabin = SCNNode(geometry: SCNBox(width: CGFloat(size.x * 0.84), height: CGFloat(size.y * 0.85),
                                             length: CGFloat(size.z * 0.5), chamferRadius: 0.15))
        cabin.geometry?.firstMaterial = WorldBuilder.pbrMaterial(UIColor(white: 0.12, alpha: 1),
                                                                 roughness: 0.1, metalness: 0.7)
        cabin.simdPosition = SIMD3<Float>(0, size.y * 0.85, -size.z * 0.08)
        chassis.addChildNode(cabin)

        let headlight = WorldBuilder.pbrMaterial(.white, roughness: 0.2)
        headlight.emission.contents = UIColor(white: 1.0, alpha: 1)
        let taillight = WorldBuilder.pbrMaterial(.red, roughness: 0.2)
        taillight.emission.contents = UIColor(red: 0.9, green: 0.05, blue: 0.05, alpha: 1)

        for side: Float in [-1, 1] {
            let front = SCNNode(geometry: SCNBox(width: 0.38, height: 0.14, length: 0.06, chamferRadius: 0.03))
            front.geometry?.firstMaterial = headlight
            front.simdPosition = SIMD3<Float>(side * size.x * 0.32, 0.06, size.z / 2 + 0.01)
            chassis.addChildNode(front)

            let back = SCNNode(geometry: SCNBox(width: 0.34, height: 0.12, length: 0.06, chamferRadius: 0.03))
            back.geometry?.firstMaterial = taillight
            back.simdPosition = SIMD3<Float>(side * size.x * 0.34, 0.08, -size.z / 2 - 0.01)
            chassis.addChildNode(back)
        }
    }

    /// Wheel order: 0 front-left, 1 front-right, 2 rear-left, 3 rear-right
    /// (left = +X because the car faces +Z). `meshes` are the model's wheel
    /// meshes (centred on their origin); nil builds placeholder tyres.
    private static func buildWheels(on chassis: SCNNode, spec: VehicleSpec, centers: [SIMD3<Float>],
                                    meshes: [SCNNode]?) -> [SCNPhysicsVehicleWheel] {
        let tireMaterial = WorldBuilder.pbrMaterial(UIColor(white: 0.06, alpha: 1), roughness: 0.9)
        let hubMaterial = WorldBuilder.pbrMaterial(UIColor(white: 0.75, alpha: 1), roughness: 0.3, metalness: 0.9)
        // Expected static suspension compression, so wheels sit where the model drew them.
        let sag = min(spec.suspensionRestLength * 0.5, 9.81 / (4 * max(spec.suspensionStiffness, 1)))

        return (0..<centers.count).map { index -> SCNPhysicsVehicleWheel in
            let center = centers[index]
            // The physics vehicle drives this node's transform; geometry lives in children.
            let wheelNode = SCNNode()
            wheelNode.simdPosition = center

            if let meshes, index < meshes.count {
                wheelNode.addChildNode(meshes[index])
            } else {
                let tire = SCNNode(geometry: SCNCylinder(radius: CGFloat(spec.wheelRadius), height: CGFloat(spec.wheelWidth)))
                tire.geometry?.firstMaterial = tireMaterial
                tire.simdEulerAngles = SIMD3<Float>(0, 0, Float.pi / 2)     // cylinder axis Y → X
                wheelNode.addChildNode(tire)

                // A bar across the hub so wheel rotation is visible.
                let hub = SCNNode(geometry: SCNBox(width: CGFloat(spec.wheelWidth + 0.02),
                                                   height: CGFloat(spec.wheelRadius * 1.3),
                                                   length: 0.08, chamferRadius: 0.02))
                hub.geometry?.firstMaterial = hubMaterial
                wheelNode.addChildNode(hub)
            }

            chassis.addChildNode(wheelNode)

            // Suspension hangs down from the connection point by the rest length.
            let connection = center + SIMD3<Float>(0, spec.suspensionRestLength - (meshes == nil ? 0 : sag), 0)
            let wheel = SCNPhysicsVehicleWheel(node: wheelNode)
            wheel.connectionPosition = SCNVector3(x: connection.x, y: connection.y, z: connection.z)
            wheel.axle = SCNVector3(x: -1, y: 0, z: 0)
            wheel.steeringAxis = SCNVector3(x: 0, y: -1, z: 0)
            wheel.radius = CGFloat(spec.wheelRadius)
            wheel.suspensionRestLength = CGFloat(spec.suspensionRestLength)
            wheel.suspensionStiffness = CGFloat(spec.suspensionStiffness)
            wheel.suspensionCompression = CGFloat(spec.suspensionCompression)
            wheel.suspensionDamping = CGFloat(spec.suspensionDamping)
            wheel.maximumSuspensionTravel = CGFloat(spec.maximumSuspensionTravelCm)
            wheel.maximumSuspensionForce = CGFloat(spec.maximumSuspensionForce)
            wheel.frictionSlip = CGFloat(spec.gripFrictionSlip)
            return wheel
        }
    }
}
