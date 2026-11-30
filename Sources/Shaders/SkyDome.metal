//
//  SkyDome.metal
//  Grand Dylan Auto VI
//
//  Procedural sky for a camera-centred dome (SCNProgram, see SkyDome.swift):
//  - time-of-day colour gradient (zenith → horizon → below-horizon haze)
//  - atmospheric sun scattering: Henyey–Greenstein Mie lobe + Rayleigh term
//  - sun disk that blooms in the HDR camera
//  - three cloud layers (cumulus, detail, high cirrus) of scrolling fbm value
//    noise with light-path self-shadowing: a second density sample toward the
//    sun darkens thick cores and lets thin edges glow when backlit (silver
//    lining), plus a forward-scattering lobe through the clouds near the sun
//  - fbm octave count comes from the uniforms (thermal governor: 5 → 3 → 2)
//  - hashed stars at night
//  Uniforms arrive in `sky` via SCNProgram.handleBinding(ofBufferNamed: "sky", ...).
//

#include <metal_stdlib>
using namespace metal;          // scn_metal uses unqualified Metal types, so this must come first
#include <SceneKit/scn_metal>

struct GDASkyNodeBuffer {
    float4x4 modelViewProjectionTransform;
};

struct GDASkyVertexIn {
    float3 position [[attribute(SCNVertexSemanticPosition)]];
};

struct GDASkyVertexOut {
    float4 position [[position]];
    float3 direction;
};

// Must match `SkyUniforms` in Sources/Rendering/TimeOfDay.swift (all float4).
struct GDASkyUniforms {
    float4 toSun;       // xyz toward the sun, w visibility
    float4 zenith;
    float4 horizon;
    float4 ground;
    float4 sunColor;    // w: disk angular radius
    float4 cloudLit;    // w: coverage
    float4 cloudShade;  // w: opacity
    float4 params;      // x time, y cloud speed, z stars, w mie strength
    float4 shaping;     // x horizon sharpness, y exposure, z fbm octaves
};

// Integer lattice hash, bit-for-bit the same as `CloudField.hash` in Swift (the
// CPU works out when a cloud covers the sun from the same field you see).
static float gda_hash(float2 p) {
    int2 i = int2(clamp(p, float2(-1000000.0), float2(1000000.0))) + int2(32768);
    uint2 q = uint2(i);
    uint h = (q.x * 1597334677u) ^ (q.y * 3812015801u);
    h = (h ^ (h >> 16)) * 0x7feb352du;
    h = (h ^ (h >> 15)) * 0x846ca68bu;
    h ^= h >> 16;
    return float(h) * (1.0 / 4294967295.0);
}

static float gda_noise(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    float2 u = f * f * (3.0 - 2.0 * f);
    float a = gda_hash(i);
    float b = gda_hash(i + float2(1.0, 0.0));
    float c = gda_hash(i + float2(0.0, 1.0));
    float d = gda_hash(i + float2(1.0, 1.0));
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

static float gda_fbm(float2 p, int octaves) {
    float sum = 0.0;
    float amplitude = 0.5;
    float norm = 0.0;
    for (int octave = 0; octave < octaves; octave++) {
        sum += amplitude * gda_noise(p);
        norm += amplitude;
        p = p * 2.03 + float2(17.1, 9.2);
        amplitude *= 0.5;
    }
    // Normalised so fewer octaves (thermal step-down) keep the same coverage.
    return sum / max(norm, 0.0001) * 0.9375;
}

vertex GDASkyVertexOut gda_skyVertex(GDASkyVertexIn in [[stage_in]],
                                     constant GDASkyNodeBuffer& scn_node [[buffer(1)]])
{
    GDASkyVertexOut out;
    out.position = scn_node.modelViewProjectionTransform * float4(in.position, 1.0);
    out.direction = in.position;   // unit sphere centred on the camera
    return out;
}

fragment half4 gda_skyFragment(GDASkyVertexOut in [[stage_in]],
                               constant GDASkyUniforms& sky [[buffer(2)]])
{
    float3 dir = normalize(in.direction);
    float3 toSun = normalize(sky.toSun.xyz);
    float sunVisible = sky.toSun.w;
    float up = dir.y;
    float above = saturate(up);

    // Time-of-day gradient.
    float horizonWeight = pow(1.0 - above, sky.shaping.x);
    float3 color = mix(sky.zenith.rgb, sky.horizon.rgb, horizonWeight);
    if (up < 0.0) {
        color = mix(sky.horizon.rgb, sky.ground.rgb, saturate(-up * 5.0));
    }

    // Atmospheric scattering around the sun.
    float cosTheta = dot(dir, toSun);
    // g 0.82, scaled 0.4: a tight aureole rather than a 20° blown-out disc
    // once bloom is on (checked in the CI smoke render toward the sun).
    float g = 0.82;
    float mieDenominator = pow(max(1.0 + g * g - 2.0 * g * cosTheta, 0.0001), 1.5);
    float mie = 0.4 * (1.0 - g * g) / (4.0 * M_PI_F * mieDenominator);
    float rayleigh = 0.75 * (1.0 + cosTheta * cosTheta);
    color += sky.sunColor.rgb * (mie * sky.params.w + 0.06 * rayleigh * horizonWeight) * sunVisible;

    // Sun disk (bright enough to bloom).
    float radius = sky.sunColor.w;
    float disk = smoothstep(cos(radius * 1.6), cos(radius), cosTheta);
    color += sky.sunColor.rgb * disk * 12.0 * sunVisible;

    // Stars.
    if (sky.params.z > 0.001 && up > 0.0) {
        float2 cell = floor(float2(atan2(dir.z, dir.x), asin(clamp(up, -1.0, 1.0))) * 180.0);
        float star = step(0.9975, gda_hash(cell));
        color += float3(star * sky.params.z * above);
    }

    // Cloud layers projected onto flat sky planes at different heights.
    if (up > 0.0) {
        int octaves = clamp(int(sky.shaping.z + 0.5), 1, 6);
        float t = sky.params.x * sky.params.y;
        float coverage = sky.cloudLit.w;
        float horizonFade = smoothstep(0.02, 0.22, up);
        float towardSun = saturate(cosTheta * 0.5 + 0.5);
        // Sun direction across the cloud plane (for the light-path sample).
        float2 sunStep = toSun.xz / max(length(toSun.xz), 0.001) * 0.18;

        // High cirrus: thin, stretched, fast; drawn first (furthest).
        float2 cirrusUV = dir.xz / (up + 0.05) * float2(0.25, 1.1);
        float cirrus = gda_fbm(cirrusUV + float2(t * 2.2, t * 0.4), max(octaves - 1, 1));
        float cirrusDensity = saturate((cirrus - 0.55) * 2.2) * horizonFade * 0.45;
        float3 cirrusColor = mix(sky.cloudShade.rgb, sky.cloudLit.rgb, 0.75)
            + sky.sunColor.rgb * pow(towardSun, 6.0) * 0.5 * sunVisible;
        color = mix(color, cirrusColor, cirrusDensity * sky.cloudShade.w);

        // Cumulus body + detail.
        float2 uv = dir.xz / (up + 0.12) * 0.7;
        float layerA = gda_fbm(uv + float2(t, t * 0.35), octaves);
        float layerB = gda_fbm(uv * 2.4 + float2(-t * 1.6, t * 0.8), max(octaves - 1, 1));
        float shape = layerA * 0.7 + layerB * 0.3;
        float density = saturate((shape - (1.0 - coverage)) / max(coverage * 0.6, 0.05)) * horizonFade;

        // Light path: how much cloud lies between this point and the sun.
        float towardA = gda_fbm(uv + sunStep + float2(t, t * 0.35), max(octaves - 2, 1));
        float pathDensity = saturate((towardA * 0.7 + layerB * 0.3 - (1.0 - coverage)) / max(coverage * 0.6, 0.05));
        float lit = exp(-pathDensity * 2.2);
        float3 cloud = mix(sky.cloudShade.rgb, sky.cloudLit.rgb, saturate(0.25 + 0.75 * lit));
        // Backlit: thin edges near the sun glow (silver lining), thick cores stay dark.
        float thin = 1.0 - density;
        float forward = pow(towardSun, 10.0);
        cloud += sky.sunColor.rgb * (forward * (0.35 + 1.4 * thin) * lit + pow(towardSun, 3.0) * 0.12) * sunVisible;
        color = mix(color, cloud, density * sky.cloudShade.w);
    }

    color *= sky.shaping.y;
    return half4(half3(color), 1.0h);
}
