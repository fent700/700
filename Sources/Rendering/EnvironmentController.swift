import Foundation
import SceneKit
import UIKit
import simd

/// Owns the time of day and everything that follows it: the sun / moon key
/// light and its soft cascaded shadows, the ambient sky fill, distance haze,
/// the procedural sky dome, camera exposure and the image-based-lighting map.
///
/// `update` and `updateView` run on SceneKit's render thread.
final class EnvironmentController {
    let timeOfDay: TimeOfDay
    let sun: SCNNode
    let fill: SCNNode
    let skyDome: SkyDome?

    private unowned let scene: SCNScene
    private let settings: RenderSettings

    // IBL regeneration happens off the render thread; the result is swapped in on the next update.
    private let iblQueue = DispatchQueue(label: "gda.environment.ibl", qos: .utility)
    private let pendingLock = NSLock()
    private var pendingEnvironment: UIImage?
    private var environmentInFlight = false
    private var lastEnvironmentHour: Float = -100
    /// Game hours between IBL refreshes. Each refresh makes SceneKit re-filter
    /// the environment, so keep it infrequent.
    private let environmentRefreshHours: Float = 0.25

    /// Direction the key light (sun / moon) travels this frame; shadows fall this way.
    private(set) var lightTravel = SIMD3<Float>(0, -1, 0)
    /// 0 … 1 around sunset and dusk (≈ 18:30 – 21:00): lifts exposure and shadow fill.
    private(set) var duskLift: Float = 0

    init(scene: SCNScene, settings: RenderSettings, timeOfDay: TimeOfDay) {
        self.scene = scene
        self.settings = settings
        self.timeOfDay = timeOfDay

        sun = EnvironmentController.makeSunNode(settings: settings)
        fill = EnvironmentController.makeFillNode()
        skyDome = settings.proceduralSky ? SkyDome(timeOfDay: timeOfDay) : nil

        scene.rootNode.addChildNode(sun)
        scene.rootNode.addChildNode(fill)
        if let skyDome { scene.rootNode.addChildNode(skyDome.node) }

        scene.fogStartDistance = CGFloat(settings.fogStart)
        scene.fogEndDistance = CGFloat(settings.fogEnd)
        scene.fogDensityExponent = 1.4

        // First environment synchronously so the first frame is lit correctly.
        let state = timeOfDay.state()
        applyEnvironment(makeEnvironmentImage(for: state))
        lastEnvironmentHour = state.hour
        apply(state)
    }

    // MARK: - Per frame

    func update(deltaTime: Float) {
        timeOfDay.advance(by: deltaTime)
        let state = timeOfDay.state()
        apply(state)

        let ready: UIImage? = pendingLock.withLock {
            defer { pendingEnvironment = nil }
            return pendingEnvironment
        }
        if let ready { applyEnvironment(ready) }

        if hourDistance(state.hour, lastEnvironmentHour) >= environmentRefreshHours {
            requestEnvironment(for: state)
        }
    }

    /// Called after the camera moved for this frame.
    func updateView(camera: SCNNode) {
        skyDome?.follow(camera.simdWorldPosition)
        if let lens = camera.camera {
            // Lift exposure at night instead of auto-exposure (which pumps on neon),
            // plus a little extra through sunset / dusk so cars and roads stay readable.
            let night = 1 - timeOfDay.state().sunVisibility
            lens.exposureOffset = CGFloat(-0.15 + 1.05 * night + 0.22 * duskLift)
        }
    }

    /// Thermal / memory budget: how far shadows reach and how soft they are.
    func applyShadowBudget(distance: Float, samples: Int) {
        guard let light = sun.light else { return }
        light.maximumShadowDistance = CGFloat(distance)
        if light.shadowSampleCount != samples {
            light.shadowSampleCount = samples    // may recompile shaders once; only on tier changes
        }
    }

    // MARK: - Lights, fog

    private func apply(_ state: TimeOfDay.State) {
        let palette = state.palette
        let hour = state.hour
        duskLift = TimeOfDay.smoothstep(18.3, 19.2, hour) * (1 - TimeOfDay.smoothstep(20.4, 21.2, hour))
        if let light = sun.light {
            light.color = ProceduralTextures.color(state.lightColor)
            light.intensity = CGFloat(state.lightIntensity)
            // Shadow opacity: softer at dusk so shaded cars / roads don't crush to black.
            let opacity = 0.3 + 0.32 * state.sunVisibility * (1 - 0.35 * duskLift)
            light.shadowColor = UIColor(white: 0, alpha: CGFloat(opacity))
        }
        // Windows, neon and lamps come up as the sun goes down.
        let darkness = 1 - TimeOfDay.smoothstep(-0.03, 0.14, state.toSun.y)
        NightLights.shared.apply(darkness: darkness)
        sun.simdPosition = SIMD3<Float>(0, 60, 0)
        let travel = simd_normalize(state.lightTravel)
        lightTravel = travel
        let up: SIMD3<Float> = abs(travel.y) > 0.98 ? SIMD3<Float>(0, 0, -1) : SIMD3<Float>(0, 1, 0)
        sun.simdLook(at: sun.simdPosition + travel, up: up, localFront: SIMD3<Float>(0, 0, -1))

        if let light = fill.light {
            light.color = ProceduralTextures.color(palette.ambient)
            light.intensity = CGFloat(palette.ambientIntensity)
        }

        // Haze takes the horizon colour so terrain dissolves into the sky.
        scene.fogColor = ProceduralTextures.color(palette.horizon)
        scene.lightingEnvironment.intensity = CGFloat(palette.iblIntensity)
    }

    // MARK: - Image-based lighting

    private func requestEnvironment(for state: TimeOfDay.State) {
        let alreadyBusy: Bool = pendingLock.withLock {
            if environmentInFlight { return true }
            environmentInFlight = true
            return false
        }
        guard !alreadyBusy else { return }
        lastEnvironmentHour = state.hour

        let width = settings.iblResolution
        let wantsBackground = skyDome == nil
        iblQueue.async { [weak self] in
            let image = ProceduralTextures.environmentSky(palette: state.palette, toSun: state.toSun,
                                                          sunVisibility: state.sunVisibility,
                                                          width: wantsBackground ? width * 2 : width,
                                                          height: wantsBackground ? width : width / 2)
            guard let self else { return }
            self.pendingLock.withLock {
                self.pendingEnvironment = image
                self.environmentInFlight = false
            }
        }
    }

    private func makeEnvironmentImage(for state: TimeOfDay.State) -> UIImage? {
        let width = skyDome == nil ? settings.iblResolution * 2 : settings.iblResolution
        return ProceduralTextures.environmentSky(palette: state.palette, toSun: state.toSun,
                                                 sunVisibility: state.sunVisibility,
                                                 width: width, height: width / 2)
    }

    private func applyEnvironment(_ image: UIImage?) {
        guard let image else { return }
        scene.lightingEnvironment.contents = image
        if skyDome == nil {
            // No procedural dome: the (lower-res) environment is also the visible sky.
            scene.background.contents = image
        } else {
            // The dome covers the background; keep it a cheap flat colour.
            scene.background.contents = ProceduralTextures.color(timeOfDay.state().palette.horizon)
        }
    }

    private func hourDistance(_ a: Float, _ b: Float) -> Float {
        let d = abs(a - b).truncatingRemainder(dividingBy: 24)
        return min(d, 24 - d)
    }

    // MARK: - Nodes

    /// Directional key light with soft, cascaded shadows. Shines along local -Z.
    private static func makeSunNode(settings: RenderSettings) -> SCNNode {
        let light = SCNLight()
        light.type = .directional
        light.intensity = 1500
        light.castsShadow = true
        light.shadowMapSize = CGSize(width: settings.shadowMapSize, height: settings.shadowMapSize)
        light.shadowSampleCount = settings.shadowSamples
        light.shadowRadius = CGFloat(settings.shadowSoftness)
        light.shadowBias = 1.5
        light.automaticallyAdjustsShadowProjection = true
        light.maximumShadowDistance = CGFloat(settings.maxShadowDistance)
        light.shadowCascadeCount = settings.shadowCascades
        light.shadowCascadeSplittingFactor = 0.25
        light.forcesBackFaceCasters = true

        let node = SCNNode()
        node.name = "Sun"
        node.light = light
        return node
    }

    private static func makeFillNode() -> SCNNode {
        let light = SCNLight()
        light.type = .ambient
        light.intensity = 220

        let node = SCNNode()
        node.name = "SkyFill"
        node.light = light
        return node
    }
}
