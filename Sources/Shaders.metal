#include <metal_stdlib>
using namespace metal;

// Motion field is one vector per 16x16 pixels, stored as HALF the movement from
// frame A to frame B, in full-resolution pixels, measured from the midpoint.
constexpr sampler lin(coord::pixel, address::clamp_to_edge, filter::linear);
constexpr sampler linN(coord::normalized, address::clamp_to_edge, filter::linear);
constant float3 kLuma = float3(0.2126, 0.7152, 0.0722);

kernel void lumaDown4(texture2d<float, access::read> src [[texture(0)]],
                      texture2d<float, access::write> dst [[texture(1)]],
                      constant uint &isColor [[buffer(0)]],
                      uint2 p [[thread_position_in_grid]]) {
    uint2 hi = uint2(src.get_width() - 1, src.get_height() - 1);
    float s = 0;
    for (uint j = 0; j < 4; j++) for (uint i = 0; i < 4; i++) {
        float4 c = src.read(min(p * 4 + uint2(i, j), hi));
        s += isColor ? dot(c.rgb, kLuma) : c.r;
    }
    dst.write(float4(s / 16), p);
}

static float cost(texture2d<float> a, texture2d<float> b, float2 c, float2 d, int r) {
    float s = 0;
    for (int j = -r; j < r; j++) for (int i = -r; i < r; i++) {
        float2 q = c + float2(i, j) + 1.0; // +0.5 window centre, +0.5 texel centre
        s += abs(a.sample(lin, q - d).r - b.sample(lin, q + d).r);
    }
    return s / float(4 * r * r);
}

kernel void motionCoarse(texture2d<float> a [[texture(0)]], texture2d<float> b [[texture(1)]],
                         texture2d<float, access::write> outp [[texture(2)]],
                         uint2 p [[thread_position_in_grid]]) {
    float best = 1e9; float2 v = 0;
    for (int j = -4; j <= 4; j++) for (int i = -4; i <= 4; i++) {
        float2 d = float2(i, j) * 0.5;
        float s = cost(a, b, float2(p), d, 2) + 0.002 * length(float2(i, j));
        if (s < best) { best = s; v = d; }
    }
    outp.write(float4(v * 16, 0, 0), p);
}

kernel void motionFine(texture2d<float> a [[texture(0)]], texture2d<float> b [[texture(1)]],
                       texture2d<float, access::read> coarse [[texture(2)]],
                       texture2d<float, access::write> outp [[texture(3)]],
                       uint2 p [[thread_position_in_grid]]) {
    int2 size = int2(coarse.get_width(), coarse.get_height());
    float2 c = float2(p) * 4 + 1.5;
    float2 v = 0;
    float best = cost(a, b, c, v, 4) - 0.003; // slight preference for standing still
    for (int j = -1; j <= 1; j++) for (int i = -1; i <= 1; i++) {
        int2 q = int2(p) + int2(i, j);
        if (any(q < 0) || any(q >= size)) continue;
        float2 d = coarse.read(uint2(q)).xy / 4;
        float s = cost(a, b, c, d, 4);
        if (s < best) { best = s; v = d; }
    }
    for (float st = 1; st > 0.1; st *= 0.5) {
        float2 o = v;
        for (int j = -1; j <= 1; j++) for (int i = -1; i <= 1; i++) {
            if (i == 0 && j == 0) continue;
            float2 d = o + float2(i, j) * st;
            float s = cost(a, b, c, d, 4);
            if (s < best) { best = s; v = d; }
        }
    }
    outp.write(float4(v * 4, 0, 0), p);
}

kernel void motionMedian(texture2d<float, access::read> inp [[texture(0)]],
                         texture2d<float, access::write> outp [[texture(1)]],
                         uint2 p [[thread_position_in_grid]]) {
    int2 hi = int2(inp.get_width() - 1, inp.get_height() - 1);
    float2 v[9]; int n = 0;
    for (int j = -1; j <= 1; j++) for (int i = -1; i <= 1; i++)
        v[n++] = inp.read(uint2(clamp(int2(p) + int2(i, j), int2(0), hi))).xy;
    for (int i = 0; i < 5; i++) for (int j = i + 1; j < 9; j++) {
        float2 lo = min(v[i], v[j]), up = max(v[i], v[j]);
        v[i] = lo; v[j] = up;
    }
    outp.write(float4(v[4], 0, 0), p);
}

struct VOut { float4 pos [[position]]; float2 uv; };

vertex VOut quadVertex(uint id [[vertex_id]]) {
    float2 q = float2((id << 1) & 2, id & 2); // 0..2 triangle
    VOut o;
    o.uv = q;
    o.pos = float4(q.x * 2 - 1, 1 - q.y * 2, 0, 1);
    return o;
}

struct Uni { float t; uint interpolate; };

fragment float4 quadFragment(VOut in [[stage_in]],
                             texture2d<float> a [[texture(0)]], texture2d<float> b [[texture(1)]],
                             texture2d<float> mv [[texture(2)]], constant Uni &u [[buffer(0)]]) {
    if (!u.interpolate) return float4(b.sample(linN, in.uv).rgb, 1);
    float2 size = float2(b.get_width(), b.get_height());
    // Vectors cover whole 16px blocks even when the frame height isn't a multiple of 16.
    float2 grid = float2(mv.get_width(), mv.get_height()) * 16.0;
    float2 h = mv.sample(linN, in.uv * size / grid).xy * 2.0 / size;
    float3 ca = a.sample(linN, in.uv - h * u.t).rgb;
    float3 cb = b.sample(linN, in.uv + h * (1.0 - u.t)).rgb;
    // Where the two disagree (cuts, things appearing), show a real frame instead of a ghost.
    float moved = abs(dot(ca - cb, kLuma));
    float bad = smoothstep(0.12, 0.30, moved);
    float3 a0 = a.sample(linN, in.uv).rgb, b0 = b.sample(linN, in.uv).rgb;
    float3 c = mix(mix(ca, cb, u.t), u.t < 0.5 ? a0 : b0, bad);
    // Things that sit still over a moving picture (subtitles, logos, black bars) stay put.
    float still = 0;
    for (int j = -1; j <= 1; j++) for (int i = -1; i <= 1; i++) {
        float2 o = in.uv + float2(i, j) / size;
        still = max(still, abs(dot(a.sample(linN, o).rgb - b.sample(linN, o).rgb, kLuma)));
    }
    float hold = max(1.0 - smoothstep(0.008, 0.030, still),
                     smoothstep(0.01, 0.06, moved - abs(dot(a0 - b0, kLuma))));
    return float4(mix(c, mix(a0, b0, u.t), hold), 1);
}
