//
//  DisplayGrade.metal
//  Final full-screen pass of the MetalFX backend: MetalFX output → drawable,
//  with a display-space 3D LUT grade (ColorGrading.filmic) on the way.
//
//  The source and destination are both sRGB textures (reads decode to linear,
//  writes encode), so the grade re-encodes to display space, samples the LUT
//  on texel centres (exact identity, no shadow clamp) and decodes again.
//  Replaces a plain blit of the same size: one texture read, one 3D sample,
//  one bilinear light-shaft sample.
//
//  Light shafts (god rays, `gda_shaftsFragment`): at quarter resolution, march
//  32 steps from each pixel toward the sun's screen position, accumulating how
//  much bright sky each step sees (decaying with distance). Palm fronds,
//  buildings and the character occlude the sky, so the rays come through the
//  gaps. The grade pass adds the result in linear light, tinted by the sun.
//

#include <metal_stdlib>
using namespace metal;

struct GdaGradeVertexOut {
    float4 position [[position]];
};

// One triangle that covers the screen.
vertex GdaGradeVertexOut gda_gradeVertex(uint vertexID [[vertex_id]]) {
    float2 corner = float2(float((vertexID << 1) & 2), float(vertexID & 2));
    GdaGradeVertexOut out;
    out.position = float4(corner * 2.0 - 1.0, 0.0, 1.0);
    return out;
}

static inline float3 gda_srgbEncode(float3 c) {
    c = saturate(c);
    return select(1.055 * pow(c, float3(1.0 / 2.4)) - 0.055, c * 12.92, c <= float3(0.0031308));
}

static inline float3 gda_srgbDecode(float3 c) {
    return select(pow((c + 0.055) / 1.055, float3(2.4)), c / 12.92, c <= float3(0.04045));
}

struct GdaGradeUniforms {
    float4 shaftColor;     // linear rgb × strength
    float2 invSize;        // 1 / destination size
    float2 pad;
};

struct GdaShaftUniforms {
    float2 sun;            // texture coordinates, may be off screen
    float2 invSize;        // 1 / shaft target size
    float aspect;          // width / height
    float threshold;       // display luminance where the sky starts to count
    float density;         // fraction of the way to the sun the march covers
    float pad;
};

fragment float4 gda_shaftsFragment(GdaGradeVertexOut in [[stage_in]],
                                   texture2d<float> source [[texture(0)]],
                                   sampler linearSampler [[sampler(0)]],
                                   constant GdaShaftUniforms &u [[buffer(0)]]) {
    float2 uv = in.position.xy * u.invSize;
    float2 step = (u.sun - uv) * (u.density / 32.0);
    float2 coord = uv;
    float decay = 1.0;
    float total = 0.0;
    for (int i = 0; i < 32; i++) {
        coord += step;
        float3 c = gda_srgbEncode(source.sample(linearSampler, coord).rgb);
        float luma = dot(c, float3(0.2126, 0.7152, 0.0722));
        // Saturated warm-white sky near the sun counts; dark silhouettes don't.
        total += smoothstep(u.threshold, u.threshold + 0.22, luma) * decay;
        decay *= 0.955;
    }
    float2 d = (uv - u.sun) * float2(u.aspect, 1.0);
    float falloff = exp(-dot(d, d) * 1.8);
    float shafts = total / 20.0 * falloff;
    return float4(shafts, shafts, shafts, 1.0);
}

fragment float4 gda_gradeFragment(GdaGradeVertexOut in [[stage_in]],
                                  texture2d<float, access::read> source [[texture(0)]],
                                  texture3d<float> lut [[texture(1)]],
                                  texture2d<float> shafts [[texture(2)]],
                                  sampler lutSampler [[sampler(0)]],
                                  constant GdaGradeUniforms &u [[buffer(0)]]) {
    float3 linearColor = source.read(uint2(in.position.xy)).rgb;
    float shaft = shafts.sample(lutSampler, in.position.xy * u.invSize).r;
    linearColor += u.shaftColor.rgb * shaft;
    float3 display = gda_srgbEncode(linearColor);
    float n = float(lut.get_width());
    float3 coord = display * ((n - 1.0) / n) + 0.5 / n;
    float3 graded = lut.sample(lutSampler, coord).rgb;
    return float4(gda_srgbDecode(graded), 1.0);
}
