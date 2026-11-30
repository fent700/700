import Foundation
import SceneKit
import UIKit
import simd

/// Owns the time of day and the whole lighting rig that follows it:
///
/// - key light: the sun (warm, soft cascaded shadows) or, at night, a cool moon
/// - hemisphere fill: a cool, shadowless "sky" directional light from above
///   (tilted away from the sun so it fills the shaded sides), plus a dimmer,
///   warmer flat ambient standing in for light bounced off the ground
/// - humid horizon haze: fog starts nearer and rises faster around golden hour
///   and takes a little of the sun's colour, so the far city melts into a warm haze
/// - the procedural sky dome, camera exposure and the image-based-lighting map
///   (sky + city skyline, made off the render thread). Applying a new map makes
///   SceneKit re-filter it on the render thread (~0.4–0.6 s on an iPhone 17), so
///   it's only rebuilt when the sky has really changed and at most every
///   2.5 minutes; in between, the map's intensity follows the time of day.
/// - the wet-road streak light (`AsphaltSurfaceShader.setLight`)
///
/// Colours are only pushed to SceneKit when they actually change, so the per-frame
/// update allocates nothing. `update` and `updateView` run on SceneKit's render thread.
final class EnvironmentController {
    let timeOfDay: TimeOfDay
    let sun: SCNNode
    /// Flat ambient: the warm ground-bounce half of the hemisphere fill.
    let fill: SCNNode
    /// Cool directional sky light from above, no shadows.
    let skyFill: SCNNode
    let skyDome: SkyDome?

    private unowned let scene: SCNScene
    private let settings: RenderSettings

    // IBL regeneration happens off the render thread; the result is swapped in on the next update.
    private let iblQueue = DispatchQueue(label: "gda.environment.ibl", qos: .utility)
    private let pendingLock = NSLock()
    private var pendingEnvironment: UIImage?
    private var environmentInFlight = false
    /// What the current IBL map was made from, and real seconds since it was applied.
    private var environmentSignature: [Float] = []
    private var sinceEnvironment: Float = 0
    private var forceEnvironment = false
    /// Real seconds between IBL refreshes at the least (each one stalls a frame
    /// or two while SceneKit re-filters the map: it was a hitch every 30 s).
    private let environmentMinInterval: Float = 150
    /// How far the sky must drift (summed colour / sun distance) before a refresh,
    /// and the jump (clock set, tier change) that refreshes straight away.
    private let environmentDrift: Float = 0.22
    private let environmentJump: Float = 1.4
    /// Equirect width of the IBL map (height is half); lowered by the thermal governor.
    private(set) var reflectionResolution: Int

    /// Direction the key light (sun / moon) travels this frame; shadows fall this way.
    private(set) var lightTravel = SIMD3<Float>(0, -1, 0)
    /// 0 … 1 around sunset and dusk (≈ 18:30 – 21:00): lifts exposure and shadow fill.
    private(set) var duskLift: Float = 0
    /// 0 … 1 around golden hour and sunset: humid haze.
    private(set) var goldenHour: Float = 0
    /// 0 by day … 1 at night: windows, neon and street lamps.
    private(set) var darkness: Float = 0
    /// Sun direction (toward the sun) and visibility, for the light shafts.
    private(set) var toSun = SIMD3<Float>(0, 1, 0)
    private(set) var sunVisibility: Float = 1
    private(set) var sunColor = SIMD3<Float>(1, 0.8, 0.6)
    /// Aerial haze for `AtmosphereTechnique`: linear in-scatter colour, extinction
    /// per metre at the ground, and the sun glow strength.
    private(set) var hazeColor = SIMD3<Float>(0.6, 0.62, 0.66)
    private(set) var hazeDensity: Float = 0.0022
    private(set) var sunGlow: Float = 0.6
    /// 0 … ~0.85: cloud in front of the sun (light shafts, road streak, glare follow it).
    private(set) var cloudOcclusion: Float = 0
    /// Cloud cover 0.15 … 0.8 (drives the wind in the trees).
    private(set) var cloudCoverage: Float = 0.48
    private var baseShadowSoftness: Float = 2.5

    // Last values pushed to SceneKit (colours are rebuilt only when these move).
    private var appliedKey = SIMD4<Float>(repeating: -1)
    private var appliedShadow: Float = -1
    private var appliedAmbient = SIMD4<Float>(repeating: -1)
    private var appliedSky = SIMD4<Float>(repeating: -1)
    private var appliedFog = SIMD3<Float>(repeating: -1)

    init(scene: SCNScene, settings: RenderSettings, timeOfDay: TimeOfDay) {
        self.scene = scene
        self.settings = settings
        self.timeOfDay = timeOfDay
        reflectionResolution = settings.iblResolution
        baseShadowSoftness = settings.shadowSoftness

        sun = EnvironmentController.makeSunNode(settings: settings)
        fill = EnvironmentController.makeFillNode()
        skyFill = EnvironmentController.makeSkyFillNode()
        skyDome = settings.proceduralSky ? SkyDome(timeOfDay: timeOfDay) : nil

        scene.rootNode.addChildNode(sun)
        scene.rootNode.addChildNode(fill)
        scene.rootNode.addChildNode(skyFill)
        if let skyDome { scene.rootNode.addChildNode(skyDome.node) }

        scene.fogStartDistance = CGFloat(settings.fogStart)
        scene.fogEndDistance = CGFloat(settings.fogEnd)
        scene.fogDensityExponent = 1.2

        // First environment synchronously so the first frame is lit correctly.
        let state = timeOfDay.state()
        applyEnvironment(makeEnvironmentImage(for: state))
        environmentSignature = EnvironmentController.signature(of: state)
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
        if let ready {
            applyEnvironment(ready)
            sinceEnvironment = 0
        }

        sinceEnvironment += max(deltaTime, 0)
        let drift = EnvironmentController.distance(EnvironmentController.signature(of: state), environmentSignature)
        if forceEnvironment || drift > environmentJump || (drift > environmentDrift && sinceEnvironment > environmentMinInterval) {
            forceEnvironment = false
            requestEnvironment(for: state)
        }
    }

    /// The sky colours and sun the IBL map is made from.
    private static func signature(of state: TimeOfDay.State) -> [Float] {
        let p = state.palette
        let sun = state.toSun * state.sunVisibility
        return [p.zenith.x, p.zenith.y, p.zenith.z, p.horizon.x, p.horizon.y, p.horizon.z,
                p.ground.x, p.ground.y, p.ground.z, sun.x, sun.y, sun.z, state.sunVisibility]
    }

    private static func distance(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count else { return .infinity }
        var sum: Float = 0
        for i in a.indices { sum += abs(a[i] - b[i]) }
        return sum
    }

    /// Called after the camera moved for this frame.
    /// 0 … 1: how much nearby street lighting falls where the player is (from
    /// `NightLightRig`), smoothed; pulls the night exposure lift back under
    /// lamps so lit streets (and headlights in them) don't blow out.
    var localLight: Float = 0
    private var smoothedLocalLight: Float = 0

    func updateView(camera: SCNNode) {
        skyDome?.follow(camera.simdWorldPosition)
        if let lens = camera.camera {
            // Lift exposure at night instead of auto-exposure (which pumps on neon),
            // plus a little extra through sunset / dusk so cars and roads stay readable.
            // A slow local adaptation: under bright lamps the lift comes back down.
            let night = 1 - timeOfDay.state().sunVisibility
            smoothedLocalLight += (localLight - smoothedLocalLight) * 0.04
            let adapt = 0.5 * smoothedLocalLight * night
            lens.exposureOffset = CGFloat(-0.15 + 1.05 * night + 0.22 * duskLift - adapt)
        }
    }

    /// Thermal / memory budget: how far shadows reach and how soft they are.
    func applyShadowBudget(distance: Float, samples: Int, mapSize: Int) {
        guard let light = sun.light else { return }
        light.maximumShadowDistance = CGFloat(distance)
        let size = CGSize(width: mapSize, height: mapSize)
        if light.shadowMapSize != size { light.shadowMapSize = size }
        if light.shadowSampleCount != samples {
            light.shadowSampleCount = samples    // may recompile shaders once; only on tier changes
        }
    }

    /// Thermal budget: IBL map width and sky cloud detail. A new width is used
    /// from the next refresh, which is requested straight away.
    func applyReflectionBudget(resolution: Int, cloudOctaves: Int) {
        timeOfDay.setCloudOctaves(cloudOctaves)
        let clamped = min(max(resolution, 64), 1024)
        guard clamped != reflectionResolution else { return }
        reflectionResolution = clamped
        forceEnvironment = true
    }

    // MARK: - Lights, fog

    private func apply(_ state: TimeOfDay.State) {
        let palette = state.palette
        let hour = state.hour
        duskLift = TimeOfDay.smoothstep(18.3, 19.2, hour) * (1 - TimeOfDay.smoothstep(20.4, 21.2, hour))
        goldenHour = TimeOfDay.smoothstep(16.6, 17.8, hour) * (1 - TimeOfDay.smoothstep(19.6, 20.4, hour))

        // Clouds over the sun: direct light drops (to ~30 %), shadows go faint and
        // soft, the haze glow and light shafts fade; a heavy sky mutes it all a bit.
        let occlusion = state.sunOcclusion
        cloudOcclusion = occlusion
        cloudCoverage = state.coverage
        let overcast = max(state.coverage - 0.55, 0) * 0.5 * state.sunVisibility
        let direct = (1 - 0.82 * occlusion) * (1 - overcast)
        // Key light.
        if let light = sun.light {
            let key = SIMD4<Float>(state.lightColor, state.lightIntensity * direct)
            if changed(key, appliedKey, colorTolerance: 0.004, scalarTolerance: 2) {
                appliedKey = key
                light.color = ProceduralTextures.color(state.lightColor)
                light.intensity = CGFloat(state.lightIntensity * direct)
            }
            // Shadow opacity: strong, crisp-edged sun shadows by day (up to 88 %),
            // a little softer at dusk so shaded cars / roads don't crush to black.
            let opacity = (0.42 + 0.46 * state.sunVisibility * (1 - 0.3 * duskLift)) * (1 - 0.7 * occlusion)
            if abs(opacity - appliedShadow) > 0.004 {
                appliedShadow = opacity
                light.shadowColor = UIColor(white: 0, alpha: CGFloat(opacity))
            }
        }
        // Windows, neon and lamps come up as the sun goes down.
        let darkness = 1 - TimeOfDay.smoothstep(-0.03, 0.14, state.toSun.y)
        self.darkness = darkness
        toSun = simd_normalize(state.toSun)
        sunVisibility = state.sunVisibility
        sunColor = state.lightColor
        NightLights.shared.apply(darkness: darkness)
        sun.simdPosition = SIMD3<Float>(0, 60, 0)
        let travel = simd_normalize(state.lightTravel)
        lightTravel = travel
        let up: SIMD3<Float> = abs(travel.y) > 0.98 ? SIMD3<Float>(0, 0, -1) : SIMD3<Float>(0, 1, 0)
        sun.simdLook(at: sun.simdPosition + travel, up: up, localFront: SIMD3<Float>(0, 0, -1))
        // Wet-road streak: the key light, scaled to emission units (≈ lux / 1000).
        AsphaltSurfaceShader.setLight(towardLight: -travel,
                                      color: state.lightColor * (state.lightIntensity / 1000 * 1.3)
                                          * (1 - 0.85 * state.sunOcclusion))
        // What puddles mirror: the sky gradient, the skyline below it, neon at night.
        let skyline = palette.horizon * 0.22 + palette.ground * 0.35 + palette.ambient * 0.04
        AsphaltSurfaceShader.setSky(zenith: palette.zenith * 1.25, horizon: palette.horizon * 1.35,
                                    ground: skyline, neon: darkness * 0.3)

        // Hemisphere fill: cool sky from above (tilted to the shaded side) and a
        // warmer, dimmer flat bounce.
        let cool = simd_mix(palette.zenith * 2.2, SIMD3<Float>(0.62, 0.68, 0.82), SIMD3<Float>(repeating: 0.6))
        let skyColor = simd_clamp(cool, SIMD3<Float>(repeating: 0), SIMD3<Float>(repeating: 1))
        // Fills are dimmer in full sun, so shadows read darker and crisper; under
        // cloud the sky takes over as the light source (flatter, brighter fill).
        let fillScale = 1 - 0.28 * state.sunVisibility * (1 - occlusion) + 0.14 * occlusion
        let sky = SIMD4<Float>(skyColor, palette.ambientIntensity * 0.85 * fillScale)
        if let light = skyFill.light, changed(sky, appliedSky, colorTolerance: 0.004, scalarTolerance: 1) {
            appliedSky = sky
            light.color = ProceduralTextures.color(skyColor)
            light.intensity = CGFloat(sky.w)
        }
        var away = SIMD3<Float>(-state.toSun.x, 0, -state.toSun.z)
        away = simd_length_squared(away) > 1e-6 ? simd_normalize(away) : SIMD3<Float>(0, 0, 1)
        // Shines down and toward the side facing away from the sun (≈ 35° off vertical).
        let skyTravel = simd_normalize(SIMD3<Float>(0, -1, 0) * 0.82 - away * 0.57)
        skyFill.simdLook(at: skyFill.simdPosition + skyTravel, up: SIMD3<Float>(0, 0, -1),
                         localFront: SIMD3<Float>(0, 0, -1))

        let bounceColor = simd_mix(palette.ambient, palette.ground * 1.6 + SIMD3<Float>(0.08, 0.06, 0.04),
                                   SIMD3<Float>(repeating: 0.35))
        let bounce = SIMD4<Float>(simd_clamp(bounceColor, SIMD3<Float>(repeating: 0), SIMD3<Float>(repeating: 1)),
                                  palette.ambientIntensity * 0.6 * fillScale)
        if let light = fill.light, changed(bounce, appliedAmbient, colorTolerance: 0.004, scalarTolerance: 1) {
            appliedAmbient = bounce
            light.color = ProceduralTextures.color(SIMD3<Float>(bounce.x, bounce.y, bounce.z))
            light.intensity = CGFloat(bounce.w)
        }

        // Humid haze: nearer and faster-rising around golden hour, tinted by the low sun.
        let humid = goldenHour * state.sunVisibility
        scene.fogStartDistance = CGFloat(settings.fogStart * (1 - 0.4 * humid))
        scene.fogDensityExponent = CGFloat(1.2 - 0.3 * humid)
        let haze = simd_mix(palette.horizon, palette.sun, SIMD3<Float>(repeating: 0.22 * humid))
        if simd_distance(haze, appliedFog) > 0.004 {
            appliedFog = haze
            scene.fogColor = ProceduralTextures.color(haze)
        }
        // Aerial haze (AtmosphereTechnique): humid Miami air, thickest around golden
        // hour; at night a dim violet glow of city light instead of sky.
        let linearHaze = SIMD3<Float>(pow(haze.x, 2.2), pow(haze.y, 2.2), pow(haze.z, 2.2))
        hazeColor = linearHaze * (1 - 0.55 * darkness) + SIMD3<Float>(0.03, 0.026, 0.03) * darkness
        hazeDensity = 0.0019 + 0.0018 * humid + 0.0004 * darkness
        sunGlow = (0.45 + 0.7 * humid) * (1 - darkness) * (1 - 0.85 * occlusion)
        // Brighter, higher-contrast reflections on paint, chrome and glass.
        scene.lightingEnvironment.intensity = CGFloat(palette.iblIntensity * 1.3)
    }

    private func changed(_ a: SIMD4<Float>, _ b: SIMD4<Float>, colorTolerance: Float, scalarTolerance: Float) -> Bool {
        simd_distance(SIMD3<Float>(a.x, a.y, a.z), SIMD3<Float>(b.x, b.y, b.z)) > colorTolerance
            || abs(a.w - b.w) > scalarTolerance
    }

    // MARK: - Image-based lighting

    private func requestEnvironment(for state: TimeOfDay.State) {
        let alreadyBusy: Bool = pendingLock.withLock {
            if environmentInFlight { return true }
            environmentInFlight = true
            return false
        }
        guard !alreadyBusy else { return }
        environmentSignature = EnvironmentController.signature(of: state)

        let width = reflectionResolution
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
        let width = skyDome == nil ? reflectionResolution * 2 : reflectionResolution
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
        light.intensity = 140

        let node = SCNNode()
        node.name = "GroundBounce"
        node.light = light
        return node
    }

    private static func makeSkyFillNode() -> SCNNode {
        let light = SCNLight()
        light.type = .directional
        light.intensity = 200
        light.castsShadow = false

        let node = SCNNode()
        node.name = "SkyFill"
        node.light = light
        node.simdPosition = SIMD3<Float>(0, 80, 0)
        return node
    }
}
