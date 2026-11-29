// Screen-space reflections on the wet streets (SCNTechnique, see WetReflections.swift).
//
// Pass 1 (half resolution): for every road pixel, rebuild its world position
// from the depth buffer, recompute the same puddle / damp mask the asphalt
// shader uses, and march the mirrored view ray through the depth buffer. Hits
// return the scene colour there (characters, cars, kerbs, lamp posts, …),
// premultiplied by the reflection weight.
// Pass 2 (full resolution): composites that over the frame (premultiplied over).
//
// Misses keep the asphalt shader's analytic sky / skyline reflection.
#include <metal_stdlib>
using namespace metal;
#include <SceneKit/scn_metal>

struct GdaQuadIn {
    float4 position [[attribute(SCNVertexSemanticPosition)]];
};

struct GdaQuadOut {
    float4 position [[position]];
    float2 uv;
};

vertex GdaQuadOut gda_ssr_vertex(GdaQuadIn in [[stage_in]]) {
    GdaQuadOut out;
    out.position = in.position;
    out.uv = float2((in.position.x + 1.0) * 0.5, (1.0 - in.position.y) * 0.5);
    return out;
}

// Same value noise as AsphaltSurfaceShader (puddle scale 0.11, two octaves).
static float gda_ssr_hash(float2 i) {
    return fract(sin(dot(i, float2(127.1, 311.7))) * 43758.5453);
}

static float gda_ssr_noise(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    float2 u = f * f * (3.0 - 2.0 * f);
    float a = gda_ssr_hash(i);
    float b = gda_ssr_hash(i + float2(1.0, 0.0));
    float c = gda_ssr_hash(i + float2(0.0, 1.0));
    float d = gda_ssr_hash(i + float2(1.0, 1.0));
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

// SceneKit doesn't fill scn_frame in DRAW_QUAD technique passes, so the camera
// comes in as technique values (WetReflections.update, every frame):
// gdaView / gdaInverseView (world <-> view) and gdaLens = (P00, P11, zNear, zFar).
// The depth buffer is reversed (near 1, far / sky 0).
static float gda_ssr_linear(float depth, float4 lens) {
    float n = lens.z, f = lens.w;
    return n * f / (depth * (n - f) - n);              // view-space z (negative)
}

static float3 gda_ssr_view(float2 uv, float depth, float4 lens) {
    float z = gda_ssr_linear(depth, lens);
    float2 ndc = float2(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0);
    return float3(-z * ndc.x / lens.x, -z * ndc.y / lens.y, z);
}

static float2 gda_ssr_project(float3 p, float4 lens) {
    float2 ndc = float2(lens.x * p.x, lens.y * p.y) / -p.z;
    return float2(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5);
}

fragment half4 gda_ssr_trace(GdaQuadOut in [[stage_in]],
                             constant float4x4& gdaView [[buffer(1)]],
                             constant float4x4& gdaInverseView [[buffer(2)]],
                             constant float4& gdaLens [[buffer(3)]],
                             texture2d<float, access::sample> colorSampler [[texture(0)]],
                             depth2d<float, access::sample> depthSampler [[texture(1)]]) {
    constexpr sampler point(coord::normalized, filter::nearest, address::clamp_to_edge);
    constexpr sampler linear(coord::normalized, filter::linear, address::clamp_to_edge);

    float2 uv = in.uv;
    float depth = depthSampler.sample(point, uv);
    if (depth <= 0.0 || depth >= 1.0) { return half4(0.0); }
    if (gdaLens.x <= 0.0) { return half4(0.0); }
    float3 view = gda_ssr_view(uv, depth, gdaLens);
    float3 world = (gdaInverseView * float4(view, 1.0)).xyz;
    if (any(isnan(world)) || any(isinf(world))) { return half4(0.0); }

    // Streets only: inside the city square the only surfaces this low are the
    // roads and their markings (blocks, sidewalks and parks sit on a 15 cm kerb).
    if (world.y > 0.06 || world.y < -0.2 || abs(world.x) > 147.0 || abs(world.z) > 147.0) { return half4(0.0); }
    float distance = length(view);
    float range = 1.0 - smoothstep(55.0, 85.0, distance);
    if (range <= 0.0) { return half4(0.0); }

    // Up-facing check from neighbouring depths (skips shoe soles, tyre walls).
    float2 texel = float2(1.0 / float(depthSampler.get_width()), 1.0 / float(depthSampler.get_height()));
    float3 viewX = gda_ssr_view(uv + float2(texel.x * 2.0, 0.0), depthSampler.sample(point, uv + float2(texel.x * 2.0, 0.0)), gdaLens);
    float3 viewY = gda_ssr_view(uv + float2(0.0, texel.y * 2.0), depthSampler.sample(point, uv + float2(0.0, texel.y * 2.0)), gdaLens);
    float3 upView = normalize((gdaView * float4(0.0, 1.0, 0.0, 0.0)).xyz);
    float3 faceNormal = normalize(cross(viewY - view, viewX - view));
    if (abs(dot(faceNormal, upView)) < 0.85) { return half4(0.0); }

    // Puddles (sharp) and damp asphalt (weaker), as in the asphalt shader at wetness 0.55.
    float noise = gda_ssr_noise(world.xz * 0.11) * 0.65 + gda_ssr_noise(world.xz * 0.11 * 2.7 + float2(13.7, 7.3)) * 0.35;
    float puddle = smoothstep(0.55, 0.64, noise) * saturate(0.55 * 1.6);
    float damp = saturate(0.55 * (0.25 + 1.1 * noise));
    float reflectivity = saturate(puddle + damp * 0.32) * range;
    if (reflectivity < 0.02) { return half4(0.0); }

    float3 V = normalize(view);
    float3 R = reflect(V, upView);
    float cosTheta = saturate(dot(-V, upView));
    float fresnel = 0.02 + 0.98 * pow(1.0 - cosTheta, 5.0);
    float weight = reflectivity * clamp(fresnel * 1.5 + 0.18, 0.0, 0.92);

    // March: geometric steps (fine near the surface, long further out), jittered
    // per pixel so the step pattern dithers away instead of banding.
    float jitter = fract(52.9829189 * fract(dot(in.position.xy, float2(0.06711056, 0.00583715))));
    float t = 0.12 * (1.0 + jitter);
    float previousT = 0.0;
    float hitT = -1.0;
    float2 hitUV = float2(0.0);
    for (int i = 0; i < 18; i++) {
        float3 p = view + R * t;
        if (p.z >= -0.05) { break; }
        float2 suv = gda_ssr_project(p, gdaLens);
        if (any(suv < 0.0) || any(suv > 1.0)) { break; }
        float sceneDepth = depthSampler.sample(point, suv);
        float sceneZ = gda_ssr_linear(sceneDepth, gdaLens);
        float behind = sceneZ - p.z; // > 0: the ray passed behind the visible surface
        if (behind > 0.0 && behind < 0.35 + 0.05 * t) {
            // Refine between the last miss and this step.
            float lo = previousT, hi = t;
            for (int k = 0; k < 5; k++) {
                float mid = 0.5 * (lo + hi);
                float3 q = view + R * mid;
                float2 quv = gda_ssr_project(q, gdaLens);
                float qz = gda_ssr_linear(depthSampler.sample(point, quv), gdaLens);
                if (qz - q.z > 0.0) { hi = mid; } else { lo = mid; }
            }
            hitT = hi;
            hitUV = gda_ssr_project(view + R * hi, gdaLens);
            break;
        }
        previousT = t;
        t *= 1.33;
    }
    if (hitT < 0.0) { return half4(0.0); }

    // The road itself is never a valid hit (rays leave it upward).
    float3 hitWorld = (gdaInverseView * float4(view + R * hitT, 1.0)).xyz;
    if (hitWorld.y < 0.05) { return half4(0.0); }

    float2 edge = min(hitUV, 1.0 - hitUV);
    float confidence = smoothstep(0.0, 0.06, min(edge.x, edge.y)) * (1.0 - smoothstep(14.0, 30.0, hitT));
    float3 color = colorSampler.sample(linear, hitUV).rgb;
    float w = weight * confidence;
    return half4(half3(color * w), half(w));
}

fragment half4 gda_ssr_composite(GdaQuadOut in [[stage_in]],
                                 texture2d<float, access::sample> colorSampler [[texture(0)]],
                                 texture2d<float, access::sample> reflectSampler [[texture(1)]]) {
    constexpr sampler point(coord::normalized, filter::nearest, address::clamp_to_edge);
    constexpr sampler linear(coord::normalized, filter::linear, address::clamp_to_edge);
    float4 scene = colorSampler.sample(point, in.uv);
    float4 reflection = reflectSampler.sample(linear, in.uv);   // premultiplied
    return half4(half3(scene.rgb * (1.0 - reflection.a) + reflection.rgb), half(scene.a));
}

// Debug view for tools/shader-smoke (not used by the game). Top quarter: the
// camera values arrived (R = P00 / 4, G = zNear * 10, B = camera height / 4).
// Below: R = raw depth, G = ground mask with the finite-far depth model,
// B = ground mask assuming infinite-far reversed depth.
fragment half4 gda_ssr_debug(GdaQuadOut in [[stage_in]],
                             constant float4x4& gdaView [[buffer(1)]],
                             constant float4x4& gdaInverseView [[buffer(2)]],
                             constant float4& gdaLens [[buffer(3)]],
                             texture2d<float, access::sample> colorSampler [[texture(0)]],
                             depth2d<float, access::sample> depthSampler [[texture(1)]]) {
    constexpr sampler point(coord::normalized, filter::nearest, address::clamp_to_edge);
    if (in.uv.y < 0.25) {
        return half4(half(saturate(gdaLens.x / 4.0)), half(saturate(gdaLens.z * 10.0)),
                     half(saturate(gdaInverseView[3][1] / 4.0)), 1.0h);
    }
    float depth = depthSampler.sample(point, in.uv);
    float3 view = gda_ssr_view(in.uv, depth, gdaLens);
    float3 world = (gdaInverseView * float4(view, 1.0)).xyz;
    float zInf = -gdaLens.z / max(depth, 1e-6);
    float2 ndc = float2(in.uv.x * 2.0 - 1.0, 1.0 - in.uv.y * 2.0);
    float3 viewInf = float3(-zInf * ndc.x / gdaLens.x, -zInf * ndc.y / gdaLens.y, zInf);
    float3 worldInf = (gdaInverseView * float4(viewInf, 1.0)).xyz;
    float groundFinite = abs(world.y) < 0.08 ? 1.0 : 0.0;
    float groundInfinite = abs(worldInf.y) < 0.08 ? 1.0 : 0.0;
    return half4(half(depth), half(groundFinite), half(groundInfinite), 1.0h);
}

fragment half4 gda_ssr_show(GdaQuadOut in [[stage_in]],
                            texture2d<float, access::sample> colorSampler [[texture(0)]],
                            texture2d<float, access::sample> reflectSampler [[texture(1)]]) {
    constexpr sampler point(coord::normalized, filter::nearest, address::clamp_to_edge);
    return half4(half3(reflectSampler.sample(point, in.uv).rgb), 1.0h);
}
