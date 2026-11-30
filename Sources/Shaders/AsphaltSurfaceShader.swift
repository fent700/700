import Foundation
import SceneKit
import simd

/// Wet-asphalt surface shader (SceneKit's equivalent of a RealityKit
/// `CustomMaterial` surface shader). It's Metal source that SceneKit injects
/// into its physically based shader at the `.surface` entry point, so the
/// road keeps SceneKit's shadows, IBL reflections and fog. Also used on
/// sidewalks with lower wetness.
///
/// What it does per pixel:
/// - world-space two-octave value noise → high-contrast damp patches and puddles
/// - roughness: dry asphalt 0.85, damp 0.35, puddles 0.03 (see below); wet
///   areas darken the albedo (puddles most: a film of water over black tar)
/// - **mirror reflections**: puddles (and, softer, damp patches) add an
///   analytic reflection of the sky along `reflect(−V, N)`, weighted by Schlick
///   Fresnel: the zenith → horizon sunset gradient, a sharp sun / moon glint,
///   the skyline below the horizon and, at night, a magenta / cyan neon band.
///   That's the 0.03-roughness mirror; SceneKit's own GGX lobe stays ≥ 0.14,
///   because a GGX peak grows as 1/α² and at 0.03 the moon became a blinding orb
/// - **street-lamp streaks**: up to six nearby lamp heads (chosen on the CPU,
///   `setLamps`) each leave a long vertical reflection streak toward the viewer
///   on wet asphalt at dusk and night, Vice City style
/// - micro-normal grain: an analytic-gradient value-noise bump at ~4 cm
///   scale tilts the normal slightly near the camera (not in puddles), plus
///   matching roughness grain; both fade with screen footprint and by 70 m so
///   they never shimmer
/// - Schlick-weighted roughness drop at grazing angles → the long glossy sheen
///   you see down a street toward the low sun
/// - roughness rises with distance (45 → 120 m) so reflections fall back to
///   blurrier IBL mips instead of aliasing
/// - anisotropic light streak: the sun / moon reflection on wet patches is
///   stretched toward the viewer and narrow across, like real wet roads,
///   added through `emission` so it also blooms
/// - roughness never drops below `0.14`: with GGX the highlight's peak grows
///   as 1/α², so near-mirror puddles turned the moon into a tiny, blinding
///   white-blue orb. The streak above replaces it with a soft, elongated one
/// - every effect is gone by ~125 m, so the far LOD material (no shader, no
///   normal map) swaps in without a visible pop
///
/// `setLight` must be called when the key light moves (EnvironmentController
/// does, only when it changes noticeably, so there's no per-frame allocation).
enum AsphaltSurfaceShader {
    static let wetnessKey = "gdaWetness"
    static let puddleScaleKey = "gdaPuddleScale"
    static let lightDirectionKey = "gdaLightDir"
    static let lightColorKey = "gdaLightColor"
    static let skyZenithKey = "gdaSkyZenith"
    static let skyHorizonKey = "gdaSkyHorizon"
    static let skyGroundKey = "gdaSkyGround"
    static let neonKey = "gdaNeon"
    static let lampColorKey = "gdaLampColor"
    static let lampCount = 6
    static func lampKey(_ i: Int) -> String { "gdaLamp\(i)" }

    static let source = """
    #pragma arguments
    float gdaWetness;
    float gdaPuddleScale;
    float3 gdaLightDir;
    float3 gdaLightColor;
    float3 gdaSkyZenith;
    float3 gdaSkyHorizon;
    float3 gdaSkyGround;
    float gdaNeon;
    float3 gdaLampColor;
    float4 gdaLamp0;
    float4 gdaLamp1;
    float4 gdaLamp2;
    float4 gdaLamp3;
    float4 gdaLamp4;
    float4 gdaLamp5;

    #pragma body
    float3 gdaWorld = (scn_frame.inverseViewTransform * float4(_surface.position, 1.0)).xyz;
    float gdaDist = length(_surface.position);
    float3 gdaUp = normalize((scn_frame.viewTransform * float4(0.0, 1.0, 0.0, 0.0)).xyz);
    float3 gdaAxisX = normalize((scn_frame.viewTransform * float4(1.0, 0.0, 0.0, 0.0)).xyz);
    float3 gdaAxisZ = normalize((scn_frame.viewTransform * float4(0.0, 0.0, 1.0, 0.0)).xyz);
    float gdaRange = 1.0 - smoothstep(90.0, 125.0, gdaDist);

    // Octave 1 (large puddle shapes).
    float2 gdaP = gdaWorld.xz * gdaPuddleScale;
    float2 gdaI = floor(gdaP);
    float2 gdaF = fract(gdaP);
    float2 gdaU = gdaF * gdaF * (3.0 - 2.0 * gdaF);
    float gdaA = fract(sin(dot(gdaI, float2(127.1, 311.7))) * 43758.5453);
    float gdaB = fract(sin(dot(gdaI + float2(1.0, 0.0), float2(127.1, 311.7))) * 43758.5453);
    float gdaC = fract(sin(dot(gdaI + float2(0.0, 1.0), float2(127.1, 311.7))) * 43758.5453);
    float gdaD = fract(sin(dot(gdaI + float2(1.0, 1.0), float2(127.1, 311.7))) * 43758.5453);
    float gdaN = mix(mix(gdaA, gdaB, gdaU.x), mix(gdaC, gdaD, gdaU.x), gdaU.y) * 0.65;

    // Octave 2 (ragged edges).
    gdaP = gdaWorld.xz * gdaPuddleScale * 2.7 + float2(13.7, 7.3);
    gdaI = floor(gdaP);
    gdaF = fract(gdaP);
    gdaU = gdaF * gdaF * (3.0 - 2.0 * gdaF);
    gdaA = fract(sin(dot(gdaI, float2(127.1, 311.7))) * 43758.5453);
    gdaB = fract(sin(dot(gdaI + float2(1.0, 0.0), float2(127.1, 311.7))) * 43758.5453);
    gdaC = fract(sin(dot(gdaI + float2(0.0, 1.0), float2(127.1, 311.7))) * 43758.5453);
    gdaD = fract(sin(dot(gdaI + float2(1.0, 1.0), float2(127.1, 311.7))) * 43758.5453);
    gdaN += mix(mix(gdaA, gdaB, gdaU.x), mix(gdaC, gdaD, gdaU.x), gdaU.y) * 0.35;

    // Water only lies on (near-)horizontal faces: curb sides and slab edges stay dry.
    float gdaFlat = saturate((dot(normalize(_surface.geometryNormal), gdaUp) - 0.7) * 3.3);
    float gdaPuddle = smoothstep(0.52, 0.66, gdaN) * saturate(gdaWetness * 1.6) * gdaRange * gdaFlat;
    float gdaDamp = saturate(gdaWetness * (0.25 + 1.1 * gdaN)) * gdaRange * gdaFlat;

    // Wet surfaces absorb more light; standing water over tar is nearly black.
    // In a puddle the road is under a film of water: dark, and its texture
    // barely reads (pulled toward its own average), so the reflection is what you see.
    float3 gdaAlbedo = _surface.diffuse.rgb * mix(1.0, 0.55, saturate(gdaDamp));
    float gdaLuma = dot(gdaAlbedo, float3(0.3, 0.59, 0.11));
    _surface.diffuse.rgb = mix(gdaAlbedo, float3(gdaLuma) * 0.3, gdaPuddle);

    // Micro grain close to the camera: value noise with its analytic gradient,
    // used for both a roughness grain and a small normal tilt.
    // ~4 cm aggregate; faded by screen footprint (fwidth) so it only shows
    // where a pixel resolves it: no shimmer or moiré at range.
    float2 gdaQ = gdaWorld.xz * 23.0;
    float gdaDetail = (1.0 - smoothstep(25.0, 70.0, gdaDist)) * (1.0 - smoothstep(0.35, 0.9, length(fwidth(gdaQ))));
    float2 gdaQi = floor(gdaQ);
    float2 gdaQf = fract(gdaQ);
    float2 gdaQu = gdaQf * gdaQf * (3.0 - 2.0 * gdaQf);
    float2 gdaQd = 6.0 * gdaQf * (1.0 - gdaQf);
    float gdaH00 = fract(sin(dot(gdaQi, float2(41.3, 289.1))) * 15731.743);
    float gdaH10 = fract(sin(dot(gdaQi + float2(1.0, 0.0), float2(41.3, 289.1))) * 15731.743);
    float gdaH01 = fract(sin(dot(gdaQi + float2(0.0, 1.0), float2(41.3, 289.1))) * 15731.743);
    float gdaH11 = fract(sin(dot(gdaQi + float2(1.0, 1.0), float2(41.3, 289.1))) * 15731.743);
    float gdaGrain = mix(mix(gdaH00, gdaH10, gdaQu.x), mix(gdaH01, gdaH11, gdaQu.x), gdaQu.y);
    float2 gdaSlope = float2(mix(gdaH10 - gdaH00, gdaH11 - gdaH01, gdaQu.y) * gdaQd.x,
                             mix(gdaH01 - gdaH00, gdaH11 - gdaH10, gdaQu.x) * gdaQd.y);

    // Dry 0.85 (with grain), damp 0.35, puddles at the GGX floor (their 0.03
    // mirror look comes from the analytic reflection below).
    float gdaRough = max(_surface.roughness, 0.85) * mix(1.0, 0.85 + 0.3 * gdaGrain, gdaDetail);
    gdaRough = mix(gdaRough, 0.35, saturate(gdaDamp * 1.3));
    gdaRough = mix(gdaRough, 0.14, gdaPuddle);

    // Grazing-angle sheen (Schlick weight on N·V).
    float gdaNdotV = saturate(dot(normalize(_surface.normal), normalize(_surface.view)));
    float gdaFresnel = pow(1.0 - gdaNdotV, 5.0);
    gdaRough = mix(gdaRough, gdaRough * 0.35, gdaFresnel * (0.35 + 0.65 * gdaWetness) * gdaRange);
    // Far away, reflections settle into blurrier prefiltered mips.
    gdaRough = mix(gdaRough, max(gdaRough, 0.45), smoothstep(45.0, 120.0, gdaDist));
    _surface.roughness = clamp(gdaRough, 0.14, 1.0);

    // Puddles are flat; distant normal-map detail is flattened to stop shimmer;
    // up close (outside puddles) the micro grain tilts the normal a little.
    float gdaFlatten = saturate(gdaPuddle + (1.0 - gdaDetail) * 0.6);
    float3 gdaNormal = normalize(mix(_surface.normal, gdaUp, gdaFlatten));
    float gdaMicro = 0.06 * gdaDetail * (1.0 - saturate(gdaPuddle * 1.5));
    gdaNormal = normalize(gdaNormal - (gdaAxisX * gdaSlope.x + gdaAxisZ * gdaSlope.y) * gdaMicro);
    _surface.normal = gdaNormal;

    // Anisotropic streak of the key light on wet patches: in the ground plane,
    // the half vector may stray far toward / away from the viewer (T) but very
    // little sideways (B), which stretches the highlight down the road.
    float3 gdaL = normalize((scn_frame.viewTransform * float4(gdaLightDir, 0.0)).xyz);
    float3 gdaV = normalize(_surface.view);
    float3 gdaHalf = normalize(gdaL + gdaV);
    float3 gdaT = gdaV - gdaUp * dot(gdaV, gdaUp);
    float gdaTLength = length(gdaT);
    gdaT = gdaTLength > 0.0001 ? gdaT / gdaTLength : gdaAxisX;
    float3 gdaBi = cross(gdaUp, gdaT);
    float gdaHUp = max(dot(gdaHalf, gdaUp), 0.05);
    float gdaHT = dot(gdaHalf, gdaT) / gdaHUp;
    float gdaHB = dot(gdaHalf, gdaBi) / gdaHUp;
    // Streaks are long only at grazing angles (looking down a street); looking
    // steeply down they shrink to a short glint instead of spokes across the road.
    float gdaGrazing = 1.0 - saturate(dot(gdaNormal, gdaV));
    float gdaStretch = mix(0.003, 1.0, smoothstep(0.35, 0.85, gdaGrazing));
    float gdaStreak = exp(-(gdaHT * gdaHT) / (0.09 * gdaStretch) - (gdaHB * gdaHB) / 0.0016);
    float gdaWetMask = saturate(gdaPuddle + gdaDamp * 0.35) * gdaRange;
    float gdaLightAbove = saturate(dot(gdaL, gdaUp) * 8.0);
    float gdaStreakFresnel = 0.04 + 0.96 * pow(1.0 - saturate(dot(gdaNormal, gdaV)), 5.0);
    _surface.emission.rgb += gdaLightColor * (gdaStreak * gdaStreakFresnel * gdaWetMask * gdaLightAbove);

    // Mirror reflection of the sky (puddles sharp, damp patches dimmer), Schlick-weighted.
    float3 gdaR = reflect(-gdaV, gdaNormal);
    float3 gdaRw = normalize((scn_frame.inverseViewTransform * float4(gdaR, 0.0)).xyz);
    float3 gdaSunW = normalize(gdaLightDir);
    float gdaElevation = gdaRw.y;
    float3 gdaSky = mix(gdaSkyHorizon, gdaSkyZenith, smoothstep(0.02, 0.6, gdaElevation));
    // Skyline silhouettes below a ragged line just above the horizon.
    float gdaAzimuth = atan2(gdaRw.x, gdaRw.z);
    float gdaSkyline = 0.03 + 0.09 * fract(sin(floor(gdaAzimuth * 18.0) * 91.7) * 4375.85);
    gdaSky = mix(gdaSky, gdaSkyGround, smoothstep(gdaSkyline, gdaSkyline - 0.02, gdaElevation));
    float gdaSunDot = max(dot(gdaRw, gdaSunW), 0.0);
    gdaSky += gdaLightColor * (pow(gdaSunDot, 900.0) * 9.0 + pow(gdaSunDot, 24.0) * 0.35) * step(0.0, gdaSunW.y);
    // City neon bouncing off the wet street at night: magenta / cyan banding near the horizon.
    float3 gdaNeonColor = mix(float3(1.0, 0.45, 0.6), float3(0.45, 0.8, 1.0), 0.5 + 0.5 * sin(gdaAzimuth * 6.0));
    gdaSky += gdaNeonColor * gdaNeon * exp(-gdaElevation * gdaElevation / 0.006) * 0.8;
    float gdaSchlick = 0.02 + 0.98 * pow(1.0 - saturate(dot(gdaNormal, gdaV)), 5.0);
    float gdaMirror = saturate(gdaPuddle + gdaDamp * 0.28) * gdaRange;
    _surface.emission.rgb += gdaSky * (gdaSchlick * gdaMirror);

    // Street-lamp streaks: long and thin, stretched toward the viewer.
    float4 gdaLamps[6] = { gdaLamp0, gdaLamp1, gdaLamp2, gdaLamp3, gdaLamp4, gdaLamp5 };
    float3 gdaLampSum = float3(0.0);
    for (int gdaK = 0; gdaK < 6; gdaK++) {
        float4 gdaLamp = gdaLamps[gdaK];
        if (gdaLamp.w <= 0.0) { continue; }
        float3 gdaToLamp = gdaLamp.xyz - gdaWorld;
        float gdaLampDist = length(gdaToLamp);
        float3 gdaLv = normalize((scn_frame.viewTransform * float4(gdaToLamp / gdaLampDist, 0.0)).xyz);
        float3 gdaLh = normalize(gdaLv + gdaV);
        float gdaLUp = max(dot(gdaLh, gdaUp), 0.05);
        float gdaLT = dot(gdaLh, gdaT) / gdaLUp;
        float gdaLB = dot(gdaLh, gdaBi) / gdaLUp;
        // Softer and shorter than a mirror streak: wet asphalt is rough, so the
        // lamp reads as an elongated glow on the wet patches, not a bright pole.
        float gdaLampStreak = exp(-(gdaLT * gdaLT) / (0.06 * gdaStretch) - (gdaLB * gdaLB) / 0.004);
        gdaLampSum += gdaLampStreak * gdaLamp.w / (1.0 + gdaLampDist * gdaLampDist * 0.002);
    }
    _surface.emission.rgb += gdaLampColor * gdaLampSum * (gdaStreakFresnel * 0.7 + 0.15)
        * saturate(gdaMirror * 1.2 + gdaDamp * 0.15) * (0.3 + 0.7 * smoothstep(0.3, 0.8, gdaGrazing));
    """

    /// Every material carrying the shader (including LOD copies), for `setLight`.
    private static let lock = NSLock()
    private static var materials: [SCNMaterial] = []
    private static var lastDirection = SIMD3<Float>(0, -2, 0)
    private static var lastColor = SIMD3<Float>(-1, -1, -1)

    /// Adds the shader to a road / sidewalk material. `wetness` 0 (dry) ... 1 (just rained).
    static func apply(to material: SCNMaterial, wetness: Float, puddleScale: Float = 0.11) {
        var modifiers = material.shaderModifiers ?? [:]
        modifiers[.surface] = source
        material.shaderModifiers = modifiers
        material.setValue(NSNumber(value: wetness), forKey: wetnessKey)
        material.setValue(NSNumber(value: puddleScale), forKey: puddleScaleKey)
        material.setValue(NSValue(scnVector3: SCNVector3(SIMD3<Float>(0.3, 0.8, 0.2))), forKey: lightDirectionKey)
        material.setValue(NSValue(scnVector3: SCNVector3(SIMD3<Float>(0, 0, 0))), forKey: lightColorKey)
        let sky = currentSky()
        material.setValue(NSValue(scnVector3: SCNVector3(sky.zenith)), forKey: skyZenithKey)
        material.setValue(NSValue(scnVector3: SCNVector3(sky.horizon)), forKey: skyHorizonKey)
        material.setValue(NSValue(scnVector3: SCNVector3(sky.ground)), forKey: skyGroundKey)
        material.setValue(NSNumber(value: sky.neon), forKey: neonKey)
        material.setValue(NSValue(scnVector3: SCNVector3(SIMD3<Float>(1.0, 0.72, 0.42))), forKey: lampColorKey)
        for i in 0..<lampCount {
            material.setValue(NSValue(scnVector4: SCNVector4(SIMD4<Float>(0, -100, 0, 0))), forKey: lampKey(i))
        }
        // The streak is written to emission; a (black) emission colour makes sure
        // SceneKit's shader includes the emission term.
        if material.emission.contents == nil {
            material.emission.contents = CGColor(gray: 0, alpha: 1)
        }
        // A thin, fairly rough clear coat: a little extra wet sheen up close
        // without a second pinpoint highlight. LODSystem strips it (and the
        // normal map) at range.
        material.clearCoat.contents = NSNumber(value: 0.1 * wetness)
        material.clearCoatRoughness.contents = NSNumber(value: 0.32)
        register(material)
    }

    /// Copies the shader arguments from one material to another (used when
    /// LODSystem builds the mid-range copy) and registers the copy for `setLight`.
    static func copyArguments(from source: SCNMaterial, to target: SCNMaterial) {
        // Only read the keys back from materials we configured (KVC on an
        // unset key isn't guaranteed to be safe).
        guard isApplied(to: source) else { return }
        for key in [wetnessKey, puddleScaleKey, lightDirectionKey, lightColorKey, skyZenithKey, skyHorizonKey,
                    skyGroundKey, neonKey, lampColorKey] + (0..<lampCount).map(lampKey) {
            if let value = source.value(forKey: key) {
                target.setValue(value, forKey: key)
            }
        }
        register(target)
    }

    static func isApplied(to material: SCNMaterial) -> Bool {
        material.shaderModifiers?[.surface] == source
    }

    /// Key light for the streak: `towardLight` in world space, `color` already
    /// scaled by brightness (≈ lux / 1000). Ignored unless it changed noticeably.
    static func setLight(towardLight: SIMD3<Float>, color: SIMD3<Float>) {
        lock.lock()
        defer { lock.unlock() }
        let direction = simd_normalize(towardLight)
        guard simd_dot(direction, lastDirection) < 0.99995 || simd_distance(color, lastColor) > 0.01 else { return }
        lastDirection = direction
        lastColor = color
        let directionValue = NSValue(scnVector3: SCNVector3(direction))
        let colorValue = NSValue(scnVector3: SCNVector3(color))
        for material in materials {
            material.setValue(directionValue, forKey: lightDirectionKey)
            material.setValue(colorValue, forKey: lightColorKey)
        }
    }

    private static var sky = (zenith: SIMD3<Float>(0.3, 0.45, 0.7), horizon: SIMD3<Float>(0.8, 0.6, 0.45),
                              ground: SIMD3<Float>(0.08, 0.08, 0.1), neon: Float(0))
    private static var lamps: [SIMD4<Float>] = []

    private static func currentSky() -> (zenith: SIMD3<Float>, horizon: SIMD3<Float>, ground: SIMD3<Float>, neon: Float) {
        lock.withLock { sky }
    }

    /// Sky colours the puddles reflect (linear, scaled to the sky dome's brightness)
    /// and the night neon strength. Ignored unless something changed noticeably.
    static func setSky(zenith: SIMD3<Float>, horizon: SIMD3<Float>, ground: SIMD3<Float>, neon: Float) {
        lock.lock()
        defer { lock.unlock() }
        let changed = simd_distance(zenith, sky.zenith) > 0.01 || simd_distance(horizon, sky.horizon) > 0.01
            || simd_distance(ground, sky.ground) > 0.01 || abs(neon - sky.neon) > 0.01
        guard changed else { return }
        sky = (zenith, horizon, ground, neon)
        let values: [(String, Any)] = [(skyZenithKey, NSValue(scnVector3: SCNVector3(zenith))),
                                       (skyHorizonKey, NSValue(scnVector3: SCNVector3(horizon))),
                                       (skyGroundKey, NSValue(scnVector3: SCNVector3(ground))),
                                       (neonKey, NSNumber(value: neon))]
        for material in materials {
            for (key, value) in values { material.setValue(value, forKey: key) }
        }
    }

    /// Lamp heads for the reflection streaks: xyz world position, w brightness
    /// (0 = off). Up to `lampCount`; only pushed when the set changes.
    static func setLamps(_ heads: [SIMD4<Float>]) {
        lock.lock()
        defer { lock.unlock() }
        guard heads != lamps else { return }
        lamps = heads
        var values: [NSValue] = []
        for i in 0..<lampCount {
            values.append(NSValue(scnVector4: SCNVector4(i < heads.count ? heads[i] : SIMD4<Float>(0, -100, 0, 0))))
        }
        for material in materials {
            for i in 0..<lampCount { material.setValue(values[i], forKey: lampKey(i)) }
        }
    }

    private static func register(_ material: SCNMaterial) {
        lock.lock()
        defer { lock.unlock() }
        if !materials.contains(where: { $0 === material }) { materials.append(material) }
        // Pick up the current light right away.
        if lastColor.x >= 0 {
            material.setValue(NSValue(scnVector3: SCNVector3(lastDirection)), forKey: lightDirectionKey)
            material.setValue(NSValue(scnVector3: SCNVector3(lastColor)), forKey: lightColorKey)
        }
    }
}
