// CITY zone blocks: a see-through tint that fades away close to the camera, so the block you are
// standing at (a 20 m mixed-use wall on Bloor) doesn't wash the whole screen (2026-11-28 walk).
// The camera's world position comes in through the material's custom vector (xyz), set by
// CityLayer as the phone moves; w is the emissive strength. (RealityKit's surface uniforms have no
// camera position: build 48 failed on `camera_position`.)
#include <metal_stdlib>
#include <RealityKit/RealityKit.h>
using namespace metal;

[[visible]]
void zoneBlockSurface(realitykit::surface_parameters params)
{
    auto surface = params.surface();
    half3 tint = half3(params.material_constants().base_color_tint());
    float4 custom = params.uniforms().custom_parameter();
    float d = distance(params.geometry().world_position(), custom.xyz);
    float fade = smoothstep(3.0, 9.0, d);                    // clear within 3 m, full from 9 m
    surface.set_base_color(tint);
    surface.set_emissive_color(tint * half(custom.w));
    surface.set_roughness(half(1.0));
    surface.set_metallic(half(0.0));
    surface.set_opacity(half(float(params.material_constants().opacity_scale()) * fade));
}
