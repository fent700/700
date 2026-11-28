import Foundation
import SceneKit
import simd

/// Third-person orbit camera that follows a moving target.
///
/// Hierarchy: `rootNode` (at the smoothed focus point, yaw) -> pitch node ->
/// `cameraNode` (pushed back along +Z by the boom length, looking down -Z at the focus).
///
/// Collision: every frame a sphere is swept from the focus to where the camera
/// wants to be (`obstructionTest`, against buildings, walls, palm trunks, lamp
/// posts and the camera-only volumes round shrubs and palm crowns). If something
/// is in the way the boom shortens at once to stay in front of it, then eases back
/// out when the view clears, so the camera never ends up inside geometry.
///
/// Auto-recentre: after `autoAlignDelay` seconds without manual look input the
/// yaw (and pitch, if given) follow a critically damped spring toward the
/// requested angle, so after a turn the camera swings round and settles behind
/// the car without overshoot or wobble.
///
/// All methods are called on SceneKit's render thread.
final class CameraRig {
    static let defaultFieldOfView: Float = 62

    let rootNode = SCNNode()
    let cameraNode = SCNNode()
    private let pitchNode = SCNNode()
    private let camera = SCNCamera()

    /// yaw 0 puts the camera on the target's +Z side, looking toward -Z.
    private(set) var yaw: Float = 0
    /// Negative values look down at the focus point.
    private(set) var pitch: Float = -0.32
    /// Requested boom length (smoothed toward the caller's distance).
    private(set) var distance: Float
    /// Boom length actually used this frame (≤ `distance` when obstructed).
    private(set) var clearDistance: Float
    private var focus: SIMD3<Float>
    private var fieldOfView: Float = CameraRig.defaultFieldOfView
    private var timeSinceLook: Float = 100
    private var yawVelocity: Float = 0

    var pitchRange: ClosedRange<Float> = -1.25 ... -0.02
    var baseFieldOfView: Float = CameraRig.defaultFieldOfView
    /// Extra degrees of FOV at full speed (see `update`'s `fovBoost`).
    var maxFieldOfViewBoost: Float = 20
    var followSharpness: Float = 12
    var distanceSharpness: Float = 4
    var fieldOfViewSharpness: Float = 3
    /// Seconds without manual look input before auto-align kicks in.
    var autoAlignDelay: Float = 1.2
    /// Pitch easing toward a requested resting pitch.
    var pitchAlignSharpness: Float = 1.6

    /// Sweeps the collision probe from `from` to `to` (world space) and returns the
    /// fraction of the way it got before touching something, or nil if clear.
    var obstructionTest: ((SIMD3<Float>, SIMD3<Float>) -> Float?)?
    /// Closest the camera may be pulled to the focus.
    var minimumDistance: Float = 0.9
    /// How fast the boom grows back once the view is clear (it shrinks instantly).
    var clearSharpness: Float = 3.5

    init(focusPoint: SIMD3<Float>, distance: Float) {
        self.focus = focusPoint
        self.distance = distance
        self.clearDistance = distance

        camera.fieldOfView = CGFloat(fieldOfView)
        camera.zNear = 0.1
        camera.zFar = 900
        if RenderSettings.current.hdrAndBloom {
            // HDR so emissive neon / street lamps bloom; mild vignette and saturation.
            camera.wantsHDR = true
            camera.wantsExposureAdaptation = false
            camera.exposureOffset = -0.15
            camera.bloomIntensity = 0.55
            camera.bloomThreshold = 0.9
            camera.bloomBlurRadius = 10
            camera.vignettingPower = 0.7
            camera.vignettingIntensity = 0.3
            camera.saturation = 1.12
            camera.contrast = 0.08
        }
        cameraNode.camera = camera
        cameraNode.name = "PlayerCamera"

        rootNode.name = "CameraRig"
        rootNode.addChildNode(pitchNode)
        pitchNode.addChildNode(cameraNode)

        applyTransform()
    }

    /// Manual orbit from the right-hand drag zone. `delta` is in screen points.
    func addLook(_ delta: SIMD2<Float>, sensitivity: Float) {
        guard delta != .zero else { return }
        yaw = shortestAngle(from: 0, to: yaw - delta.x * sensitivity)
        pitch = clamp(pitch - delta.y * sensitivity, pitchRange)
        timeSinceLook = 0
        yawVelocity = 0
    }

    /// Smoothly follows `target`.
    /// - Parameters:
    ///   - alignYaw: when non-nil, the yaw to settle on after `autoAlignDelay`
    ///     seconds without manual look input (e.g. behind a moving car).
    ///   - alignSmoothTime: roughly how long (s) the recentre takes; smaller is snappier.
    ///   - alignPitch: optional resting pitch to ease back to while aligning.
    ///   - fovBoost: 0 ... 1, scales `maxFieldOfViewBoost` (speed effect).
    func update(deltaTime: Float, target: SIMD3<Float>, distance desiredDistance: Float,
                alignYaw: Float?, alignSmoothTime: Float = 0.6, alignPitch: Float? = nil, fovBoost: Float) {
        let dt = max(deltaTime, 0)
        timeSinceLook += dt

        focus += (target - focus) * smoothingFactor(followSharpness, dt)
        distance += (desiredDistance - distance) * smoothingFactor(distanceSharpness, dt)

        if let alignYaw, timeSinceLook > autoAlignDelay, dt > 0 {
            yaw = smoothDampAngle(current: yaw, target: alignYaw, smoothTime: alignSmoothTime, dt: dt)
            if let alignPitch {
                pitch += (clamp(alignPitch, pitchRange) - pitch) * smoothingFactor(pitchAlignSharpness, dt)
            }
        } else {
            yawVelocity = 0
        }

        let targetFOV = baseFieldOfView + maxFieldOfViewBoost * clamp(fovBoost, 0 ... 1)
        fieldOfView += (targetFOV - fieldOfView) * smoothingFactor(fieldOfViewSharpness, dt)
        camera.fieldOfView = CGFloat(fieldOfView)

        resolveObstruction(dt: dt)
        applyTransform()
    }

    /// Critically damped spring on an angle (Unity-style SmoothDamp, wrap-aware).
    private func smoothDampAngle(current: Float, target: Float, smoothTime: Float, dt: Float) -> Float {
        let omega = 2 / max(smoothTime, 0.05)
        let x = omega * dt
        let decay = 1 / (1 + x + 0.48 * x * x + 0.235 * x * x * x)
        let change = -shortestAngle(from: current, to: target)          // current - target, wrapped
        let temp = (yawVelocity + omega * change) * dt
        yawVelocity = (yawVelocity - omega * temp) * decay
        let result = target + (change + temp) * decay
        return shortestAngle(from: 0, to: result)
    }

    /// Shortens the boom so a sphere around the camera stays clear of geometry.
    private func resolveObstruction(dt: Float) {
        var allowed = distance
        if let obstructionTest {
            let direction = boomDirection()
            let wanted = focus + direction * distance
            if let fraction = obstructionTest(focus, wanted) {
                allowed = max(minimumDistance, distance * min(max(fraction, 0), 1) - 0.08)
            }
        }
        if allowed < clearDistance {
            clearDistance = allowed                                      // pull in at once: never inside a wall
        } else {
            clearDistance += (allowed - clearDistance) * smoothingFactor(clearSharpness, dt)
        }
        clearDistance = min(clearDistance, distance)
    }

    /// Unit vector from the focus to the camera for the current yaw / pitch.
    private func boomDirection() -> SIMD3<Float> {
        let yawRotation = simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0))
        let pitchRotation = simd_quatf(angle: pitch, axis: SIMD3<Float>(1, 0, 0))
        return (yawRotation * pitchRotation).act(SIMD3<Float>(0, 0, 1))
    }

    private func applyTransform() {
        rootNode.simdPosition = focus
        rootNode.simdEulerAngles = SIMD3<Float>(0, yaw, 0)
        pitchNode.simdEulerAngles = SIMD3<Float>(pitch, 0, 0)
        cameraNode.simdPosition = SIMD3<Float>(0, 0, clearDistance)
    }
}
