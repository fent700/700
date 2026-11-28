//
//  TestBlock.metal
//  Grand Dylan Auto VI
//
//  SCNProgram shaders for the test block. Xcode compiles every .metal file in
//  the target into the app's default.metallib; MetalShaders.swift binds these
//  functions to a SceneKit material by name.
//

#include <metal_stdlib>
using namespace metal;          // scn_metal uses unqualified Metal types, so this must come first
#include <SceneKit/scn_metal>

// Per-node transforms. SceneKit fills the members of the `scn_node` argument by name.
struct GDANodeBuffer {
    float4x4 modelTransform;
    float4x4 modelViewProjectionTransform;
};

struct GDAVertexIn {
    float3 position [[attribute(SCNVertexSemanticPosition)]];
    float3 normal   [[attribute(SCNVertexSemanticNormal)]];
    float2 texcoord [[attribute(SCNVertexSemanticTexcoord0)]];
};

struct GDAVertexOut {
    float4 position [[position]];
    float3 worldNormal;
    float2 texcoord;
};

// Direction the sunlight travels, in world space.
// Keep in sync with GameConfig.sunTravelDirection (Sources/App/GameConfig.swift).
constant float3 kSunTravelDirection = float3(0.8, -0.35, 0.3);

vertex GDAVertexOut gda_testBlockVertex(GDAVertexIn in [[stage_in]],
                                        constant GDANodeBuffer& scn_node [[buffer(1)]])
{
    GDAVertexOut out;
    out.position    = scn_node.modelViewProjectionTransform * float4(in.position, 1.0);
    out.worldNormal = (scn_node.modelTransform * float4(in.normal, 0.0)).xyz;
    out.texcoord    = in.texcoord;
    return out;
}

fragment half4 gda_testBlockFragment(GDAVertexOut in [[stage_in]],
                                     constant SCNSceneBuffer& scn_frame [[buffer(0)]])
{
    float3 n     = normalize(in.worldNormal);
    float3 toSun = -normalize(kSunTravelDirection);

    float diffuse = saturate(dot(n, toSun));
    float sky     = 0.5 + 0.5 * n.y;   // cheap hemisphere ambient

    // Scrolling diagonal stripes: visible proof the custom Metal shader is live.
    float band   = fract((in.texcoord.x + in.texcoord.y) * 3.0 - scn_frame.time * 0.4);
    float stripe = smoothstep(0.45, 0.5, band) - smoothstep(0.95, 1.0, band);

    float3 orange = float3(1.00, 0.45, 0.15);
    float3 pink   = float3(0.95, 0.15, 0.45);
    float3 albedo = mix(orange, pink, stripe);

    float3 color = albedo * (0.30 * sky + 0.85 * diffuse);
    return half4(half3(color), 1.0h);
}
