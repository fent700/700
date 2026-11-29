import Foundation
import SceneKit

/// How the final image reaches the screen.
enum UpscalingMode: String {
    /// SCNView at full native resolution.
    case native
    /// SCNView rendering at `renderScale`; Core Animation stretches it (bilinear).
    case systemScale
    /// SCNRenderer into an offscreen texture at `renderScale`, upscaled with
    /// MetalFX spatial scaling into the native drawable. Falls back to
    /// `systemScale` automatically if unsupported or if frames come out blank.
    case metalFX
}

/// Every rendering knob in one place, with a preset tuned as a starting point
/// for the base iPhone 17 (A19, 5-core GPU, 2622×1206 @ 30 FPS).
///
/// The numbers are budgets to profile against in Instruments (Metal System
/// Trace), not measured guarantees: tune per device.
struct RenderSettings {
    // Resolution
    var upscaling: UpscalingMode
    /// Fraction of native resolution rendered before upscaling (0.5 ... 1).
    var renderScale: Float
    /// MSAA for the SCNView paths (the MetalFX path relies on the scaler's edge reconstruction).
    var antialiasing: SCNAntialiasingMode

    // Post
    var hdrAndBloom: Bool

    // Shadows (directional sun)
    var shadowMapSize: Int
    var shadowCascades: Int
    var shadowSamples: Int
    /// Penumbra softness (SceneKit shadow radius).
    var shadowSoftness: Float
    var maxShadowDistance: Float

    // Level of detail
    var lodMidDistance: Float
    var lodFarDistance: Float
    /// Dead band around each threshold so entities don't flicker between levels.
    var lodHysteresis: Float
    /// Vertex-cluster cell sizes (metres) for city chunks at mid / far range.
    var cityMidCell: Float
    var cityFarCell: Float

    // Textures
    var roadAnisotropy: Float
    var surfaceAnisotropy: Float

    // Shaders & environment
    var asphaltShader: Bool
    var proceduralSky: Bool
    /// Side of the regenerated image-based-lighting map (equirect height = half).
    var iblResolution: Int
    var fogStart: Float
    var fogEnd: Float
    /// Static chunks whose nearest point is beyond this are hidden. At or past
    /// `fogEnd` they're pure fog colour, so culling them can't pop.
    var cullDistance: Float
    /// How far (m, horizontally) an off-screen caster's shadow is assumed to reach
    /// into view when frustum culling. Bigger keeps more off-screen chunks for shadows.
    var shadowCasterReach: Float
    /// Albedo and normal maps as RGBA8 with mips instead of ETC2 (≈ +140 MB, sharper).
    var fullQualitySurfaceMaps: Bool = false

    static let iPhone17Base = RenderSettings(
        upscaling: .metalFX,
        renderScale: 0.8,                 // ≈ 2098×965 internal → 2622×1206 output
        antialiasing: .multisampling2X,
        hdrAndBloom: true,
        shadowMapSize: 2048,
        shadowCascades: 2,
        shadowSamples: 8,
        shadowSoftness: 2.5,
        maxShadowDistance: 80,
        lodMidDistance: 55,
        lodFarDistance: 130,
        lodHysteresis: 4,
        cityMidCell: 0.35,
        cityFarCell: 1.6,
        roadAnisotropy: 16,
        surfaceAnisotropy: 8,
        asphaltShader: true,
        proceduralSky: true,
        iblResolution: 512,
        fogStart: 120,
        fogEnd: 360,
        cullDistance: 360,
        shadowCasterReach: 60,
        fullQualitySurfaceMaps: true
    )

    /// Cheaper fallback for older devices.
    static let low = RenderSettings(
        upscaling: .systemScale, renderScale: 0.7, antialiasing: .none, hdrAndBloom: false,
        shadowMapSize: 1024, shadowCascades: 1, shadowSamples: 4, shadowSoftness: 1.5, maxShadowDistance: 50,
        lodMidDistance: 35, lodFarDistance: 90, lodHysteresis: 4, cityMidCell: 0.5, cityFarCell: 2.2,
        roadAnisotropy: 8, surfaceAnisotropy: 4, asphaltShader: true, proceduralSky: true,
        iblResolution: 128, fogStart: 100, fogEnd: 300, cullDistance: 300, shadowCasterReach: 40
    )

    /// The preset the game uses.
    static let current = RenderSettings.iPhone17Base
}
