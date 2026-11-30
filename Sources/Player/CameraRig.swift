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
/// Tracking: the focus follows the target on a critically damped spring
/// (`followSmoothTime`, softer `verticalSmoothTime`), so it lags a touch
/// behind sudden moves and never overshoots; `offset` (footstep bob) is added
/// on top, unsmoothed. FOV widens with speed.
///
/// Auto-recentre: after `autoAlignDelay` seconds without manual look input the
/// yaw (and pitch, if given) follow a critically damped spring toward the
/// requested angle, so after a turn the camera swings round and settles behind
/// the car without overshoot or wobble.
///
/// All methods are called on SceneKit's render thread.
final class CameraRig {
    /// Vertical FOV. 40° is ~77° horizontal in landscape on a 19.5:9 phone: closer
    /// and more filmic; wider made everything look small on a handheld screen.
    static let defaultFieldOfView: Float = 40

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
    private var focusVelocity = SIMD3<Float>(repeating: 0)
    private var offset = SIMD3<Float>(repeating: 0)
    private var fieldOfView: Float = CameraRig.defaultFieldOfView
    private var timeSinceLook: Float = 100
    private var yawVelocity: Float = 0

    // Camera feel: trauma-style shake (amplitude ∝ trauma², smooth noise), a
    // short FOV punch and a boom "dolly" for hits and close-quarters moments,
    // and motion blur scaled with speed and turning.
    private var trauma: Float = 0
    private var shakeTime: Float = 0
    private var shakeRate: Float = 18
    private var fovPunch: Float = 0
    private var fovPunchVelocity: Float = 0
    private var dolly: Float = 0
    private var dollyTarget: Float = 0
    private var dollyHold: Float = 0
    private var lastYaw: Float = 0
    private var turnRate: Float = 0
    private var motionBlur: Float = 0.1
    private var appliedMotionBlur: Float = -1
    /// Frames to hold motion blur off after a cut (teleport, snap): the
    /// velocity buffer would smear the whole screen across the jump.
    private var blurHold = 0
    /// 0 … 1 speed fraction for motion blur (set by the player each frame).
    var motionSpeed: Float = 0

    var pitchRange: ClosedRange<Float> = -1.25 ... 0.28
    var baseFieldOfView: Float = CameraRig.defaultFieldOfView
    /// Extra degrees of FOV at full speed (see `update`'s `fovBoost`).
    var maxFieldOfViewBoost: Float = 9
    /// Spring-lag (s) of the focus horizontally / vertically.
    var followSmoothTime: Float = 0.07
    var verticalSmoothTime: Float = 0.15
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
            // HDR so emissive neon / street lamps / the sun's road streak bloom
            // (subtle: only properly bright things cross the threshold). The
            // ACES-inspired filmic grade runs after this, in the MetalFX
            // backend's final pass (DisplayGradePass), not SceneKit's
            // colorGrading LUT, which crushes shadows (see ColorGrading).
            camera.wantsHDR = true
            camera.wantsExposureAdaptation = false
            camera.exposureOffset = -0.15
            camera.bloomIntensity = 0.42
            camera.bloomThreshold = 1.0
            camera.bloomBlurRadius = 12
            // Contact shadows under cars, kerbs, planters and in building corners
            // (off when the phone is hot; see PerformanceGovernor).
            camera.screenSpaceAmbientOcclusionIntensity = 0.9
            camera.screenSpaceAmbientOcclusionRadius = 0.45
            camera.screenSpaceAmbientOcclusionBias = 0.03
            camera.screenSpaceAmbientOcclusionDepthThreshold = 0.25
            camera.screenSpaceAmbientOcclusionNormalThreshold = 0.35
            camera.vignettingPower = 0.7
            camera.vignettingIntensity = 0.28
            // Always on (switching it on later would rebuild the render pipeline);
            // the amount follows speed and camera turning (see `updateFeel`).
            camera.motionBlurIntensity = 0.1
        }
        cameraNode.camera = camera
        cameraNode.name = "PlayerCamera"

        rootNode.name = "CameraRig"
        rootNode.addChildNode(pitchNode)
        pitchNode.addChildNode(cameraNode)

        applyTransform()
    }

    /// Manual orbit from the right-hand drag zone. `delta` is in screen points.
    /// Points the camera (screenshot tour / debugging): orbit yaw and pitch, held
    /// as if the player had just looked there.
    func setOrbit(yaw newYaw: Float, pitch newPitch: Float) {
        blurHold = 4
        yaw = shortestAngle(from: 0, to: newYaw)
        pitch = clamp(newPitch, pitchRange)
        timeSinceLook = 0
        yawVelocity = 0
    }

    /// Sets yaw / pitch outright (scripted shots), without a cut.
    func setAngles(yaw newYaw: Float, pitch newPitch: Float) {
        yaw = shortestAngle(from: 0, to: newYaw)
        pitch = clamp(newPitch, pitchRange)
        timeSinceLook = 0
        yawVelocity = 0
    }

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
    ///   - offset: world-space offset added after smoothing (footstep micro-bob).
    func update(deltaTime: Float, target: SIMD3<Float>, distance desiredDistance: Float,
                alignYaw: Float?, alignSmoothTime: Float = 0.6, alignPitch: Float? = nil, fovBoost: Float,
                offset newOffset: SIMD3<Float> = .zero) {
        let dt = max(deltaTime, 0)
        timeSinceLook += dt

        if dt > 0 {
            let horizontal = smoothDamp(current: SIMD2<Float>(focus.x, focus.z), target: SIMD2<Float>(target.x, target.z),
                                        velocity: SIMD2<Float>(focusVelocity.x, focusVelocity.z),
                                        smoothTime: followSmoothTime, dt: dt)
            let vertical = smoothDamp(current: SIMD2<Float>(focus.y, 0), target: SIMD2<Float>(target.y, 0),
                                      velocity: SIMD2<Float>(focusVelocity.y, 0), smoothTime: verticalSmoothTime, dt: dt)
            focus = SIMD3<Float>(horizontal.value.x, vertical.value.x, horizontal.value.y)
            focusVelocity = SIMD3<Float>(horizontal.velocity.x, vertical.velocity.x, horizontal.velocity.y)
            // A teleport (respawn, entering a far car) shouldn't swing the camera across the map.
            if simd_distance(focus, target) > 25 {
                focus = target
                focusVelocity = .zero
                blurHold = 4
            }
        }
        offset = newOffset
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
        updateFeel(dt: dt)
        camera.fieldOfView = CGFloat(fieldOfView + fovPunch)

        resolveObstruction(dt: dt)
        applyTransform()
    }

    // MARK: - Feel

    /// Adds camera shake: `amount` 0 … 1 (0.1 a footstep-sized bump, 0.3 a
    /// crash, 0.6 a big hit); stacks, capped at 1, decays in about a second.
    /// `rate` is the shake frequency (Hz-ish): low for heavy thumps, high for
    /// sharp jolts.
    func shake(_ amount: Float, rate: Float = 18) {
        trauma = min(trauma + amount, 1)
        shakeRate = rate
    }

    /// FOV punch in degrees (negative zooms in, e.g. -2.5 for a punch landing),
    /// sprung back.
    func punch(fov: Float) {
        fovPunchVelocity += fov * 14
    }

    /// Pulls the boom in by `metres` for `hold` seconds, then eases back out
    /// (close-quarters moments: carjacks, a knife fight, getting up).
    func dollyIn(_ metres: Float, hold: Float) {
        dollyTarget = max(dollyTarget, metres)
        dollyHold = max(dollyHold, hold)
    }

    private func updateFeel(dt: Float) {
        guard dt > 0 else { return }
        trauma = max(trauma - dt * 1.4, 0)
        shakeTime += dt
        // Underdamped spring back to zero for the FOV punch.
        let stiffness: Float = 160, damping: Float = 15
        fovPunchVelocity += (-stiffness * fovPunch - damping * fovPunchVelocity) * dt
        fovPunch += fovPunchVelocity * dt
        fovPunch = clamp(fovPunch, -8 ... 8)
        if dollyHold > 0 {
            dollyHold -= dt
            dolly += (dollyTarget - dolly) * smoothingFactor(6, dt)
        } else {
            dollyTarget = 0
            dolly += (0 - dolly) * smoothingFactor(2.2, dt)
        }
        // Motion blur: a little always (vision softness), more with speed and
        // fast camera turns; smoothed, applied only on a real change.
        if blurHold > 0 {
            // A cut: no blur across it (kept just above zero so the pass stays built).
            blurHold -= 1
            lastYaw = yaw
            turnRate = 0
            motionBlur = 0.1
            if appliedMotionBlur != 0.001, camera.motionBlurIntensity > 0 {
                appliedMotionBlur = 0.001
                camera.motionBlurIntensity = 0.001
            }
            return
        }
        let turn = abs(shortestAngle(from: lastYaw, to: yaw)) / dt
        lastYaw = yaw
        turnRate += (min(turn, 6) - turnRate) * smoothingFactor(8, dt)
        let wanted = 0.1 + 0.35 * clamp(motionSpeed, 0 ... 1) + 0.06 * min(turnRate, 4)
        motionBlur += (min(wanted, 0.6) - motionBlur) * smoothingFactor(4, dt)
        if abs(motionBlur - appliedMotionBlur) > 0.01, camera.motionBlurIntensity > 0 {
            appliedMotionBlur = motionBlur
            camera.motionBlurIntensity = CGFloat(motionBlur)
        }
    }

    /// Shake rotation (pitch, yaw, roll) for this frame.
    private func shakeAngles() -> SIMD3<Float> {
        let amount = trauma * trauma
        guard amount > 0.0001 else { return .zero }
        let t = shakeTime * shakeRate
        func noise(_ seed: Float) -> Float {
            sin(t * 1.0 + seed) * 0.55 + sin(t * 2.31 + seed * 1.7) * 0.3 + sin(t * 4.17 + seed * 2.9) * 0.15
        }
        return SIMD3<Float>(noise(1.3) * 0.035, noise(4.1) * 0.035, noise(7.7) * 0.025) * amount
    }

    /// Critically damped spring (SmoothDamp) on a 2D value.
    private func smoothDamp(current: SIMD2<Float>, target: SIMD2<Float>, velocity: SIMD2<Float>,
                            smoothTime: Float, dt: Float) -> (value: SIMD2<Float>, velocity: SIMD2<Float>) {
        let omega = 2 / max(smoothTime, 0.01)
        let x = omega * dt
        let decay = 1 / (1 + x + 0.48 * x * x + 0.235 * x * x * x)
        let change = current - target
        let temp = (velocity + omega * change) * dt
        let newVelocity = (velocity - omega * temp) * decay
        return (target + (change + temp) * decay, newVelocity)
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
            let pivot = focus + offset
            let wanted = pivot + direction * distance
            if let fraction = obstructionTest(pivot, wanted) {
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
        rootNode.simdPosition = focus + offset
        rootNode.simdEulerAngles = SIMD3<Float>(0, yaw, 0)
        pitchNode.simdEulerAngles = SIMD3<Float>(pitch, 0, 0)
        cameraNode.simdPosition = SIMD3<Float>(0, 0, max(clearDistance - dolly, minimumDistance * 0.8))
        cameraNode.simdEulerAngles = shakeAngles()
    }
}
