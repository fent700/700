import Foundation
import SceneKit
import simd

/// Third-person orbit camera that follows a moving target.
///
/// Hierarchy: `rootNode` (at the smoothed focus point, yaw) -> pitch node ->
/// `cameraNode` (pushed back along +Z by `distance`, looking down -Z at the focus).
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
    private(set) var distance: Float
    private var focus: SIMD3<Float>
    private var fieldOfView: Float = CameraRig.defaultFieldOfView
    private var timeSinceLook: Float = 100

    var pitchRange: ClosedRange<Float> = -1.25 ... -0.02
    var baseFieldOfView: Float = CameraRig.defaultFieldOfView
    /// Extra degrees of FOV at full speed (see `update`'s `fovBoost`).
    var maxFieldOfViewBoost: Float = 20
    var followSharpness: Float = 12
    var distanceSharpness: Float = 4
    var fieldOfViewSharpness: Float = 3
    /// Seconds without manual look input before auto-align kicks in.
    var autoAlignDelay: Float = 1.2
    var autoAlignSharpness: Float = 2.5

    init(focusPoint: SIMD3<Float>, distance: Float) {
        self.focus = focusPoint
        self.distance = distance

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
    }

    /// Smoothly follows `target`.
    /// - Parameters:
    ///   - alignYaw: when non-nil, the yaw to drift back to after `autoAlignDelay`
    ///     seconds without manual look input (e.g. behind a moving car).
    ///   - fovBoost: 0 ... 1, scales `maxFieldOfViewBoost` (speed effect).
    func update(deltaTime: Float, target: SIMD3<Float>, distance desiredDistance: Float,
                alignYaw: Float?, fovBoost: Float) {
        let dt = max(deltaTime, 0)
        timeSinceLook += dt

        focus += (target - focus) * smoothingFactor(followSharpness, dt)
        distance += (desiredDistance - distance) * smoothingFactor(distanceSharpness, dt)

        if let alignYaw, timeSinceLook > autoAlignDelay {
            yaw += shortestAngle(from: yaw, to: alignYaw) * smoothingFactor(autoAlignSharpness, dt)
            yaw = shortestAngle(from: 0, to: yaw)
        }

        let targetFOV = baseFieldOfView + maxFieldOfViewBoost * clamp(fovBoost, 0 ... 1)
        fieldOfView += (targetFOV - fieldOfView) * smoothingFactor(fieldOfViewSharpness, dt)
        camera.fieldOfView = CGFloat(fieldOfView)

        applyTransform()
    }

    private func applyTransform() {
        rootNode.simdPosition = focus
        rootNode.simdEulerAngles = SIMD3<Float>(0, yaw, 0)
        pitchNode.simdEulerAngles = SIMD3<Float>(pitch, 0, 0)
        cameraNode.simdPosition = SIMD3<Float>(0, 0, distance)
    }
}
