// Screen-space street reflections and aerial haze (SCNTechnique, see
// AtmosphereTechnique.swift).
//
// Pass 1 (half resolution, gda_ssr_trace): for every road pixel, rebuild its
// world position from the depth buffer, recompute the asphalt shader's puddle /
// damp mask, and march the mirrored view ray through the depth buffer. Hits
// return the scene colour there (characters, cars, kerbs, lamp posts, …),
// premultiplied by the reflection weight. Misses keep the asphalt shader's
// analytic sky / skyline reflection.
// Pass 2 (full resolution, gda_ssr_composite): lays the reflections over the
// frame, then applies height-dependent aerial haze: exponential extinction
// integrated along each view ray (denser near the ground), in-scattered sky
// colour plus a forward-scattering sun glow.
//
// SceneKit leaves scn_frame empty in DRAW_QUAD passes; the camera and lighting
// arrive as technique symbols, packed by field name into GdaFrame (buffer 0).
#include <metal_stdlib>
using namespace metal;
#include <SceneKit/scn_metal>

struct GdaFrame {
    float4x4 gdaView;          // world -> view
    float4x4 gdaInverseView;   // view -> world (camera transform)
    float4 gdaLens;            // P00, P11, zNear, zFar
    float4 gdaSun;             // direction toward the sun, visibility
    float4 gdaSunColor;        // linear rgb, glow strength
    float4 gdaHaze;            // linear in-scatter rgb, extinction per metre at the ground
    float4 gdaParams;          // x: reflections on, y: haze height falloff (1/m), z: haze on, w: fade to black
    float4 gdaVision;          // x: bottom shade, y: edge blur, z: desaturation, w: red edges
    float4 gdaVision2;         // x: heartbeat squeeze 0…1, y: width / height, z: flash, w: full-screen blur (weapon wheel)
    float4 gdaVision3;         // x: Focus grey-out 0…1
};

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
                             constant GdaFrame& frame [[buffer(0)]],
                             texture2d<float, access::sample> colorSampler [[texture(0)]],
                             depth2d<float, access::sample> depthSampler [[texture(1)]]) {
    if (frame.gdaParams.x < 0.5) { return half4(0.0); }
    const float4x4 gdaView = frame.gdaView;
    const float4x4 gdaInverseView = frame.gdaInverseView;
    const float4 gdaLens = frame.gdaLens;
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

    // Standing water mirrors; damp asphalt only gives a faint, blurred sheen.
    // (A strong reflection over the whole damp road took on the road's mottled
    // wet/dry pattern and looked like the road texture, not water.) Same mask
    // as the asphalt shader at wetness 0.55.
    float noise = gda_ssr_noise(world.xz * 0.11) * 0.65 + gda_ssr_noise(world.xz * 0.11 * 2.7 + float2(13.7, 7.3)) * 0.35;
    float puddle = smoothstep(0.52, 0.66, noise);
    float damp = saturate(0.55 * (0.25 + 1.1 * noise));
    float reflectivity = saturate(puddle * 0.97 + damp * 0.1 * (1.0 - puddle)) * range;
    if (reflectivity < 0.02) { return half4(0.0); }

    float3 V = normalize(view);
    float3 R = reflect(V, upView);
    float cosTheta = saturate(dot(-V, upView));
    float fresnel = 0.02 + 0.98 * pow(1.0 - cosTheta, 5.0);
    float weight = reflectivity * clamp(fresnel * 1.6 + 0.35, 0.0, 0.95);

    // March: geometric steps (fine near the surface, long further out), jittered
    // per pixel so the step pattern dithers away instead of banding.
    float jitter = fract(52.9829189 * fract(dot(in.position.xy, float2(0.06711056, 0.00583715))));
    float t = 0.12 * (1.0 + 0.4 * jitter);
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
                                 constant GdaFrame& frame [[buffer(0)]],
                                 texture2d<float, access::sample> colorSampler [[texture(0)]],
                                 depth2d<float, access::sample> depthSampler [[texture(1)]],
                                 texture2d<float, access::sample> reflectSampler [[texture(2)]]) {
    constexpr sampler point(coord::normalized, filter::nearest, address::clamp_to_edge);
    constexpr sampler linear(coord::normalized, filter::linear, address::clamp_to_edge);
    float4 scene = colorSampler.sample(point, in.uv);
    float3 color = scene.rgb;

    // Vision: the edges of the frame are slightly soft (a lens / eye feel), more
    // when hurt. Disc blur of the scene, weighted toward the corners; the
    // centre stays sharp. Reflections and haze are added on top as usual.
    float4 vision = frame.gdaVision;
    float aspect = max(frame.gdaVision2.y, 0.5);
    float2 fromCentre = (in.uv - 0.5) * float2(aspect, 1.0);
    float radial = length(fromCentre) / (0.5 * length(float2(aspect, 1.0)));     // 0 centre … 1 corner
    float squeeze = frame.gdaVision2.x;
    float full = saturate(frame.gdaVision2.w);
    float edge = max(smoothstep(0.5 - 0.15 * squeeze, 1.0, radial) * vision.y, full);
    if (edge > 0.03) {
        float2 texel = 1.0 / float2(float(colorSampler.get_width()), float(colorSampler.get_height()));
        float radius = edge * (7.0 + 9.0 * full);
        float3 sum = color * 2.0;
        float total = 2.0;
        // One ring of 8 bilinear taps for the slight resting softness; a second,
        // inner ring only when it's strong (hurt, the weapon wheel).
        bool strong = edge > 0.22;
        for (int i = 0; i < 8; i++) {
            float angle = float(i) * 0.785398 + 0.3927;
            float2 offset = float2(cos(angle), sin(angle)) * radius * texel;
            sum += colorSampler.sample(linear, in.uv + offset).rgb;
            total += 1.0;
            if (strong) {
                sum += colorSampler.sample(linear, in.uv + offset * 0.45).rgb;
                total += 1.0;
            }
        }
        color = mix(color, sum / total, saturate(edge * 2.5));
        if (full > 0.01) {
            // Weapon wheel: a slight red / cyan split, like a lens pulled out of focus.
            float2 split = (in.uv - 0.5) * texel * 9.0 * full * 60.0 * 0.02;
            float r = colorSampler.sample(linear, in.uv + split).r;
            float b = colorSampler.sample(linear, in.uv - split).b;
            color = mix(color, float3(mix(color.r, r, 0.6), color.g, mix(color.b, b, 0.6)), full);
        }
    }
    if (frame.gdaParams.x > 0.5) {
        // 3×3 tent filter over the half-resolution trace (premultiplied, so
        // averaging is correct): no per-pixel march speckle, soft water edges.
        // Five bilinear taps (centre + diagonals, each covering four texels): the
        // same smoothing as a 3×3 tent at about half the reads.
        float2 rt = 1.0 / float2(float(reflectSampler.get_width()), float(reflectSampler.get_height()));
        float4 reflection = reflectSampler.sample(linear, in.uv) * 4.0;
        reflection += reflectSampler.sample(linear, in.uv + float2(0.75, 0.75) * rt);
        reflection += reflectSampler.sample(linear, in.uv + float2(-0.75, 0.75) * rt);
        reflection += reflectSampler.sample(linear, in.uv + float2(0.75, -0.75) * rt);
        reflection += reflectSampler.sample(linear, in.uv + float2(-0.75, -0.75) * rt);
        reflection /= 8.0;
        color = color * (1.0 - reflection.a) + reflection.rgb;
    }

    float depth = depthSampler.sample(point, in.uv);
    if (frame.gdaParams.z > 0.5 && depth > 0.0 && depth < 1.0 && frame.gdaLens.x > 0.0) {
        float3 view = gda_ssr_view(in.uv, depth, frame.gdaLens);
        float3 world = (frame.gdaInverseView * float4(view, 1.0)).xyz;
        float3 eye = frame.gdaInverseView[3].xyz;
        float distance = length(view);
        float3 direction = (world - eye) / max(distance, 1e-3);

        // Extinction ρ(h) = ρ0·e^(−k·h), integrated from the eye to the point.
        float k = frame.gdaParams.y;
        float rise = k * (world.y - eye.y);
        float layer = abs(rise) > 1e-3 ? (1.0 - exp(-rise)) / rise : 1.0;
        float depthOptical = frame.gdaHaze.w * distance * exp(-k * max(eye.y, 0.0)) * layer;
        float transmittance = exp(-depthOptical);

        // In-scattering: sky light, plus forward (Mie-like) scattering toward the sun.
        float cosSun = saturate(dot(direction, frame.gdaSun.xyz));
        float glow = frame.gdaSunColor.w * frame.gdaSun.w * (pow(cosSun, 12.0) * 1.4 + pow(cosSun, 3.0) * 0.3);
        float3 inscatter = frame.gdaHaze.rgb + frame.gdaSunColor.rgb * glow;
        color = color * transmittance + inscatter * (1.0 - transmittance);
    }

    // Low health / hits: colour drains, the edges go dark red and pulse with
    // the heartbeat. Bottom shade: a very slight darkening along the bottom
    // edge (under the controls), stronger at speed.
    float luma = dot(color, float3(0.2126, 0.7152, 0.0722));
    color = mix(color, float3(luma), saturate(vision.z));
    // Focus: the world goes grey and a touch darker so the highlighted people
    // (white rim glow) and police (red) stand out; strong reds keep their colour.
    float focusGrey = saturate(frame.gdaVision3.x);
    if (focusGrey > 0.001) {
        float redness = saturate((color.r - max(color.g, color.b)) * 4.0 / max(color.r, 0.05) - 0.4);
        color = mix(color, float3(luma) * 0.88, focusGrey * 0.92 * (1.0 - redness));
    }
    float redMask = smoothstep(0.35 - 0.15 * squeeze, 1.05, radial) * vision.w;
    color = mix(color, float3(luma * 0.55 + 0.05, luma * 0.08, luma * 0.08), saturate(redMask));
    color *= 1.0 - smoothstep(0.55, 1.0, radial) * squeeze * 0.35;
    color += float3(0.09, 0.0, 0.0) * frame.gdaVision2.z * smoothstep(0.3, 1.0, radial);
    float bottom = smoothstep(0.62, 1.0, in.uv.y);
    color *= 1.0 - vision.x * bottom * bottom;
    color *= 1.0 - saturate(frame.gdaParams.w);
    return half4(half3(color), half(scene.a));
}

// Debug view for tools/shader-smoke (not used by the game). Top quarter: the
// camera values arrived (R = P00 / 4, G = zNear * 10, B = camera height / 4).
// Below: R = raw depth, G = ground mask (|y| < 8 cm), B = haze transmittance.
fragment half4 gda_ssr_debug(GdaQuadOut in [[stage_in]],
                             constant GdaFrame& frame [[buffer(0)]],
                             texture2d<float, access::sample> colorSampler [[texture(0)]],
                             depth2d<float, access::sample> depthSampler [[texture(1)]]) {
    constexpr sampler point(coord::normalized, filter::nearest, address::clamp_to_edge);
    if (in.uv.y < 0.25) {
        return half4(half(saturate(frame.gdaLens.x / 4.0)), half(saturate(frame.gdaLens.z * 10.0)),
                     half(saturate(frame.gdaInverseView[3][1] / 4.0)), 1.0h);
    }
    float depth = depthSampler.sample(point, in.uv);
    float3 view = gda_ssr_view(in.uv, depth, frame.gdaLens);
    float3 world = (frame.gdaInverseView * float4(view, 1.0)).xyz;
    float ground = abs(world.y) < 0.08 ? 1.0 : 0.0;
    float transmittance = exp(-frame.gdaHaze.w * length(view));
    return half4(half(depth), half(ground), half(depth > 0.0 ? transmittance : 0.0), 1.0h);
}

fragment half4 gda_ssr_show(GdaQuadOut in [[stage_in]],
                            texture2d<float, access::sample> colorSampler [[texture(0)]],
                            texture2d<float, access::sample> reflectSampler [[texture(1)]]) {
    constexpr sampler point(coord::normalized, filter::nearest, address::clamp_to_edge);
    return half4(half3(reflectSampler.sample(point, in.uv).rgb), 1.0h);
}
