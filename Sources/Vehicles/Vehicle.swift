import Foundation
import SceneKit
import simd

/// Normalised driver input.
struct VehicleInput {
    /// 0 ... 1
    var throttle: Float = 0
    /// 0 ... 1. Brakes while moving forward, reverses when (nearly) stopped.
    var brake: Float = 0
    /// -1 (full left) ... 1 (full right)
    var steering: Float = 0
    var handbrake = false

    static let neutral = VehicleInput()
}

/// Tuning data for one vehicle model. Distances in metres, forces in newtons
/// (engine) / SceneKit braking units, angles in radians.
struct VehicleSpec {
    var displayName: String
    var paintColor = SIMD3<Float>(0.85, 0.12, 0.14)
    /// File in Resources/Models (bundled as Models/<name>) to replace the box body later.
    var modelFileName: String? = nil

    // Body
    var mass: CGFloat = 1200
    /// Lower body box: width (x), height (y), length (z). The car faces +Z.
    var bodySize = SIMD3<Float>(1.8, 0.55, 4.0)
    var centerOfMassOffset = SIMD3<Float>(0, -0.42, 0)

    // Wheels & suspension
    var wheelRadius: Float = 0.36
    var wheelWidth: Float = 0.28
    /// Half the distance between left and right wheel connection points.
    var wheelTrackHalfWidth: Float = 0.82
    /// Distance from the centre to the front/rear axle.
    var axleOffset: Float = 1.3
    var wheelConnectionHeight: Float = -0.05
    var suspensionRestLength: Float = 0.3
    var suspensionStiffness: Float = 22
    var suspensionCompression: Float = 4.2
    var suspensionDamping: Float = 2.7
    var maximumSuspensionTravelCm: Float = 25
    var maximumSuspensionForce: Float = 40000

    // Drivetrain (rear-wheel drive)
    var maxEngineForce: Float = 2800        // per driven wheel
    var maxReverseForce: Float = 1600
    var topSpeedKmh: Float = 110
    var reverseTopSpeedKmh: Float = 30

    // Brakes
    var maxBrakingForce: Float = 40         // per wheel
    var coastBrakingForce: Float = 2        // engine braking with no pedal input
    var parkedBrakingForce: Float = 30      // when nobody is driving
    var handbrakeForce: Float = 70          // rear wheels

    // Steering
    var maxSteeringAngle: Float = 0.55
    var steeringLerpRate: Float = 6
    /// Fraction of `maxSteeringAngle` still available at top speed.
    var highSpeedSteeringScale: Float = 0.4

    // Grip & drift
    var gripFrictionSlip: Float = 1.4
    var driftFrictionSlip: Float = 0.55     // rear wheels while the handbrake is held
    var driftYawTorque: Float = 2600        // extra yaw assist while drifting (N·m)
    /// How fast rear grip falls toward drift grip / recovers (1/s): smooth slides in and out.
    var gripLossRate: Float = 3.2
    var gripRecoveryRate: Float = 1.6
    /// Rear grip multiplier while sliding (> 11° slip) on the throttle: holds a drift.
    var slideGripScale: Float = 0.86

    // Body motion (cosmetic, on top of the physics suspension): roll / pitch of the
    // body shell per 1 g of lateral / longitudinal acceleration, and its spring.
    var bodyRollPerG: Float = 0.06          // ≈ 3.4°
    var bodyPitchPerG: Float = 0.042        // ≈ 2.4° nose dive braking / squat accelerating
    var bodySpringHz: Float = 1.6
    var bodyDamping: Float = 0.55

    static let testCompact = VehicleSpec(displayName: "Test Compact")

    /// Low, stiff, very fast; rear-wheel drive loves the handbrake.
    static let supercar: VehicleSpec = {
        var spec = VehicleSpec(displayName: "Supercar")
        spec.mass = 1450
        spec.centerOfMassOffset = SIMD3<Float>(0, -0.38, 0)
        spec.suspensionStiffness = 28
        spec.suspensionDamping = 3.0
        spec.suspensionRestLength = 0.22
        spec.maximumSuspensionTravelCm = 18
        spec.bodyRollPerG = 0.035
        spec.bodyPitchPerG = 0.028
        spec.bodySpringHz = 2.1
        spec.maxEngineForce = 4600
        spec.maxReverseForce = 2000
        spec.topSpeedKmh = 230
        spec.maxBrakingForce = 55
        spec.maxSteeringAngle = 0.5
        spec.highSpeedSteeringScale = 0.3
        spec.gripFrictionSlip = 1.7
        spec.driftFrictionSlip = 0.6
        spec.driftYawTorque = 3600
        return spec
    }()

    /// Quick, balanced road car.
    static let sports: VehicleSpec = {
        var spec = VehicleSpec(displayName: "Sports Car")
        spec.mass = 1350
        spec.centerOfMassOffset = SIMD3<Float>(0, -0.38, 0)
        spec.suspensionStiffness = 24
        spec.suspensionDamping = 2.8
        spec.suspensionRestLength = 0.25
        spec.bodyRollPerG = 0.05
        spec.bodyPitchPerG = 0.036
        spec.maxEngineForce = 3800
        spec.topSpeedKmh = 200
        spec.maxBrakingForce = 50
        spec.gripFrictionSlip = 1.55
        spec.driftYawTorque = 3000
        return spec
    }()

    /// Heavy 4x4: soft long-travel suspension, lower top speed, forgiving.
    static let offroad: VehicleSpec = {
        var spec = VehicleSpec(displayName: "Off-roader")
        spec.mass = 2300
        spec.centerOfMassOffset = SIMD3<Float>(0, -0.5, 0)
        spec.suspensionStiffness = 16
        spec.suspensionRestLength = 0.4
        spec.suspensionDamping = 2.2
        spec.bodyRollPerG = 0.1
        spec.bodyPitchPerG = 0.065
        spec.bodySpringHz = 1.2
        spec.bodyDamping = 0.45
        spec.maximumSuspensionTravelCm = 40
        spec.maximumSuspensionForce = 80000
        spec.maxEngineForce = 5200
        spec.maxReverseForce = 2600
        spec.topSpeedKmh = 150
        spec.maxBrakingForce = 70
        spec.handbrakeForce = 100
        spec.maxSteeringAngle = 0.6
        spec.gripFrictionSlip = 1.3
        spec.driftFrictionSlip = 0.7
        spec.driftYawTorque = 4200
        return spec
    }()
}

/// Anything the player can get into and drive.
protocol Drivable: AnyObject {
    var spec: VehicleSpec { get }
    /// The chassis node (carries the physics body).
    var node: SCNNode { get }
    var input: VehicleInput { get set }
    var isOccupied: Bool { get set }
    /// Parked and locked: getting in means breaking in (slim jim) first.
    var isLocked: Bool { get set }
    /// Hazards flash for a while (break-in alarm).
    func triggerAlarm(duration: Float)
    /// Roof light bar (police pursuit).
    func setSiren(_ on: Bool)
    /// Signed: positive moving forward, negative in reverse.
    var speedKmh: Float { get }
    var worldPosition: SIMD3<Float> { get }
    /// Horizontal unit vector the car is facing.
    var forwardDirection: SIMD3<Float> { get }
    /// Chassis linear velocity (m/s, world space).
    var velocity: SIMD3<Float> { get }
    /// Push the chassis (impacts with pedestrians / props), N·s in world space.
    func applyImpulse(_ impulse: SIMD3<Float>)
    func doorWorldPositions() -> [SIMD3<Float>]
    /// Where the driver should stand after getting out.
    func exitPosition() -> SIMD3<Float>
    func update(deltaTime: TimeInterval)
}

extension Drivable {
    func nearestDoor(to point: SIMD3<Float>) -> SIMD3<Float>? {
        doorWorldPositions().min { simd_distance_squared($0, point) < simd_distance_squared($1, point) }
    }
}
