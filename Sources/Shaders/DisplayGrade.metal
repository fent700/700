//
//  DisplayGrade.metal
//  Final full-screen pass of the MetalFX backend: MetalFX output → drawable,
//  with a display-space 3D LUT grade (ColorGrading.filmic) on the way.
//
//  The source and destination are both sRGB textures (reads decode to linear,
//  writes encode), so the grade re-encodes to display space, samples the LUT
//  on texel centres (exact identity, no shadow clamp) and decodes again.
//  Replaces a plain blit of the same size: one texture read, one 3D sample.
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

fragment float4 gda_gradeFragment(GdaGradeVertexOut in [[stage_in]],
                                  texture2d<float, access::read> source [[texture(0)]],
                                  texture3d<float> lut [[texture(1)]],
                                  sampler lutSampler [[sampler(0)]]) {
    float3 linearColor = source.read(uint2(in.position.xy)).rgb;
    float3 display = gda_srgbEncode(linearColor);
    float n = float(lut.get_width());
    float3 coord = display * ((n - 1.0) / n) + 0.5 / n;
    float3 graded = lut.sample(lutSampler, coord).rgb;
    return float4(gda_srgbDecode(graded), 1.0);
}
