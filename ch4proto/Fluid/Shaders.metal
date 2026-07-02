#include <metal_stdlib>
using namespace metal;

// 2D Stam "Stable Fluids" (GDC'03) after GPU Gems ch.38, on ping-pong textures.
// Velocity is stored in grid cells/second. All kernels bounds-check gid so we
// can dispatch ceil-divided threadgroups without non-uniform support.

constexpr sampler linSmp(coord::normalized, address::clamp_to_edge, filter::linear);

static inline uint2 clampCoord(int2 c, uint w, uint h) {
    return uint2(clamp(c, int2(0), int2(int(w) - 1, int(h) - 1)));
}

kernel void k_clear(texture2d<float, access::write> tex [[texture(0)]],
                    uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= tex.get_width() || gid.y >= tex.get_height()) return;
    tex.write(float4(0), gid);
}

// Semi-Lagrangian advection — unconditionally stable, the reason this solver
// survives demo-day frame hiccups.
kernel void k_advect(texture2d<float, access::sample> src [[texture(0)]],
                     texture2d<float, access::sample> vel [[texture(1)]],
                     texture2d<float, access::write>  dst [[texture(2)]],
                     constant float &dt          [[buffer(0)]],
                     constant float &dissipation [[buffer(1)]],
                     uint2 gid [[thread_position_in_grid]])
{
    uint w = dst.get_width(), h = dst.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float2 size = float2(w, h);
    float2 uv = (float2(gid) + 0.5) / size;
    float2 v = vel.sample(linSmp, uv).xy;         // cells/sec
    float2 prev = uv - dt * v / size;
    dst.write(src.sample(linSmp, prev) * dissipation, gid);
}

// Gaussian splat: the inject(position, radius, dye|momentum) primitive.
kernel void k_splat(texture2d<float, access::read>  src [[texture(0)]],
                    texture2d<float, access::write> dst [[texture(1)]],
                    constant float2 &pt     [[buffer(0)]],   // uv
                    constant float  &radius [[buffer(1)]],   // uv units
                    constant float4 &value  [[buffer(2)]],
                    uint2 gid [[thread_position_in_grid]])
{
    uint w = dst.get_width(), h = dst.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float2 uv = (float2(gid) + 0.5) / float2(w, h);
    float2 d = uv - pt;
    float g = exp(-dot(d, d) / (radius * radius));
    dst.write(src.read(gid) + value * g, gid);
}

kernel void k_divergence(texture2d<float, access::read>  vel [[texture(0)]],
                         texture2d<float, access::write> div [[texture(1)]],
                         uint2 gid [[thread_position_in_grid]])
{
    uint w = div.get_width(), h = div.get_height();
    if (gid.x >= w || gid.y >= h) return;
    int2 g = int2(gid);
    float L = vel.read(clampCoord(g + int2(-1, 0), w, h)).x;
    float R = vel.read(clampCoord(g + int2( 1, 0), w, h)).x;
    float B = vel.read(clampCoord(g + int2(0, -1), w, h)).y;
    float T = vel.read(clampCoord(g + int2(0,  1), w, h)).y;
    div.write(float4(0.5 * ((R - L) + (T - B)), 0, 0, 0), gid);
}

kernel void k_jacobi(texture2d<float, access::read>  p    [[texture(0)]],
                     texture2d<float, access::read>  div  [[texture(1)]],
                     texture2d<float, access::write> pOut [[texture(2)]],
                     uint2 gid [[thread_position_in_grid]])
{
    uint w = pOut.get_width(), h = pOut.get_height();
    if (gid.x >= w || gid.y >= h) return;
    int2 g = int2(gid);
    float L = p.read(clampCoord(g + int2(-1, 0), w, h)).x;
    float R = p.read(clampCoord(g + int2( 1, 0), w, h)).x;
    float B = p.read(clampCoord(g + int2(0, -1), w, h)).x;
    float T = p.read(clampCoord(g + int2(0,  1), w, h)).x;
    float d = div.read(gid).x;
    pOut.write(float4((L + R + B + T - d) * 0.25, 0, 0, 0), gid);
}

kernel void k_subtractGradient(texture2d<float, access::read>  p      [[texture(0)]],
                               texture2d<float, access::read>  vel    [[texture(1)]],
                               texture2d<float, access::write> velOut [[texture(2)]],
                               uint2 gid [[thread_position_in_grid]])
{
    uint w = velOut.get_width(), h = velOut.get_height();
    if (gid.x >= w || gid.y >= h) return;
    int2 g = int2(gid);
    float L = p.read(clampCoord(g + int2(-1, 0), w, h)).x;
    float R = p.read(clampCoord(g + int2( 1, 0), w, h)).x;
    float B = p.read(clampCoord(g + int2(0, -1), w, h)).x;
    float T = p.read(clampCoord(g + int2(0,  1), w, h)).x;
    float2 v = vel.read(gid).xy - 0.5 * float2(R - L, T - B);
    velOut.write(float4(v, 0, 0), gid);
}

// ---- display: dye texture -> latte surface (brown canvas, white milk) ----

struct VOut { float4 pos [[position]]; float2 uv; };

vertex VOut v_fullscreen(uint vid [[vertex_id]])
{
    float2 pos[4] = { float2(-1, -1), float2(1, -1), float2(-1, 1), float2(1, 1) };
    VOut o;
    o.pos = float4(pos[vid], 0, 1);
    o.uv = pos[vid] * 0.5 + 0.5;
    o.uv.y = 1.0 - o.uv.y;
    return o;
}

fragment float4 f_latte(VOut in [[stage_in]],
                        texture2d<float> dye [[texture(0)]])
{
    float2 c = in.uv - 0.5;
    float r = length(c);
    float d = clamp(dye.sample(linSmp, in.uv).x, 0.0, 1.0);
    float3 crema = float3(0.32, 0.19, 0.10);
    float3 milk  = float3(0.97, 0.96, 0.93);
    float3 latte = mix(crema, milk, d);
    // cup wall + outside-the-cup background
    float inside = smoothstep(0.485, 0.475, r);
    float wall   = smoothstep(0.5, 0.485, r);
    float3 col = mix(float3(0.12), mix(float3(0.85), latte, inside), wall);
    return float4(col, 1);
}
