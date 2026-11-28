import Foundation
import SceneKit

/// Wet-asphalt surface shader (SceneKit's equivalent of a RealityKit
/// `CustomMaterial` surface shader). It's Metal source that SceneKit injects
/// into its physically based shader at the `.surface` entry point, so the
/// road keeps SceneKit's shadows, IBL reflections and fog.
///
/// What it does per pixel:
/// - world-space two-octave value noise → damp patches and puddles
/// - wet areas darken the albedo and lower roughness; puddles go glossy
///   (roughness 0.18) with a flattened normal so they reflect the sky
/// - roughness never drops below `0.14`: with GGX the sun / moon highlight's
///   peak grows as 1/α², so a near-mirror puddle turned the moon into a tiny,
///   blinding white-blue orb on the road. At 0.14 it's a soft sheen instead,
///   and the IBL reflection of the sky stays crisp enough to read as wet
/// - fine roughness grain near the camera, faded out by 70 m so it never shimmers
/// - Schlick-weighted roughness drop at grazing angles → the long glossy sheen
///   you see down a street toward the low sun
/// - every effect is gone by ~125 m, so the far LOD material (no shader, no
///   normal map) swaps in without a visible pop
enum AsphaltSurfaceShader {
    static let wetnessKey = "gdaWetness"
    static let puddleScaleKey = "gdaPuddleScale"

    static let source = """
    #pragma arguments
    float gdaWetness;
    float gdaPuddleScale;

    #pragma body
    float3 gdaWorld = (scn_frame.inverseViewTransform * float4(_surface.position, 1.0)).xyz;
    float gdaDist = length(_surface.position);
    float3 gdaUp = normalize((scn_frame.viewTransform * float4(0.0, 1.0, 0.0, 0.0)).xyz);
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

    float gdaPuddle = smoothstep(0.58, 0.7, gdaN) * gdaWetness * gdaRange;
    float gdaDamp = gdaWetness * (0.3 + 0.7 * gdaN) * gdaRange;

    // Wet surfaces absorb more light.
    _surface.diffuse.rgb *= mix(1.0, 0.6, saturate(gdaDamp * 0.7 + gdaPuddle));

    // Fine roughness grain close to the camera only.
    float gdaDetail = 1.0 - smoothstep(25.0, 70.0, gdaDist);
    float2 gdaG = floor(gdaWorld.xz * 6.0);
    float gdaGrain = fract(sin(dot(gdaG, float2(41.3, 289.1))) * 15731.743);
    float gdaRough = _surface.roughness;
    gdaRough *= mix(1.0, 0.8 + 0.4 * gdaGrain, gdaDetail);
    gdaRough = mix(gdaRough, gdaRough * 0.5, gdaDamp);
    gdaRough = mix(gdaRough, 0.18, gdaPuddle);

    // Grazing-angle sheen (Schlick weight on N·V).
    float gdaNdotV = saturate(dot(normalize(_surface.normal), normalize(_surface.view)));
    float gdaFresnel = pow(1.0 - gdaNdotV, 5.0);
    gdaRough = mix(gdaRough, gdaRough * 0.35, gdaFresnel * (0.35 + 0.65 * gdaWetness) * gdaRange);
    _surface.roughness = clamp(gdaRough, 0.14, 1.0);

    // Puddles are flat; distant normal-map detail is flattened to stop shimmer.
    float gdaFlatten = saturate(gdaPuddle * 0.9 + (1.0 - gdaDetail) * 0.6);
    _surface.normal = normalize(mix(_surface.normal, gdaUp, gdaFlatten));
    """

    /// Adds the shader to a road material. `wetness` 0 (dry) ... 1 (just rained).
    static func apply(to material: SCNMaterial, wetness: Float, puddleScale: Float = 0.11) {
        var modifiers = material.shaderModifiers ?? [:]
        modifiers[.surface] = source
        material.shaderModifiers = modifiers
        material.setValue(NSNumber(value: wetness), forKey: wetnessKey)
        material.setValue(NSNumber(value: puddleScale), forKey: puddleScaleKey)
        // A thin, fairly rough clear coat: a little extra wet sheen up close
        // without a second pinpoint highlight. LODSystem strips it (and the
        // normal map) at range.
        material.clearCoat.contents = NSNumber(value: 0.1 * wetness)
        material.clearCoatRoughness.contents = NSNumber(value: 0.32)
    }

    /// Copies the shader arguments from one material to another (used when
    /// LODSystem builds the mid-range copy).
    static func copyArguments(from source: SCNMaterial, to target: SCNMaterial) {
        // Only read the keys back from materials we configured (KVC on an
        // unset key isn't guaranteed to be safe).
        guard isApplied(to: source) else { return }
        for key in [wetnessKey, puddleScaleKey] {
            if let value = source.value(forKey: key) {
                target.setValue(value, forKey: key)
            }
        }
    }

    static func isApplied(to material: SCNMaterial) -> Bool {
        material.shaderModifiers?[.surface] == source
    }
}
