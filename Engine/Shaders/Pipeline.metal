// Clicky's pipeline: the engine's side of every recipe, compiled after it (Prelude.metal + recipe + this), so it calls
// the recipe's functions and reads its settings. The live viewfinder and the final render run the same kernels.
//
// Per pixel, in order (RECIPES.md has the contract); every recipe function also gets the sliders, s:
//   x (scene-linear) -> recipe_color -> its .w blurred at RECIPE_DETAIL_SMALL / _LARGE -> recipe_detail
//   -> recipe_glow_source, blurred at RECIPE_GLOW x width -> recipe_finish (encoded sRGB)
//   -> grain: RECIPE_GRAIN_FIELDS noise fields of recipe_grain_size, the local detail and the smoothed
//      recipe_grain_mask -> recipe_grain, added to the pixel.

// ---------------------------------------------------------------- required settings
#ifndef RECIPE_EV
#error "The recipe needs #define RECIPE_EV: its default exposure in EV (RECIPES.md)"
#endif
#ifndef RECIPE_AMBIENCE
#error "The recipe needs #define RECIPE_AMBIENCE: 0 keeps the camera's white balance, 1 is daylight (RECIPES.md)"
#endif
#if !defined(RECIPE_DETAIL_SMALL) || !defined(RECIPE_DETAIL_LARGE)
#error "The recipe needs #define RECIPE_DETAIL_SMALL and RECIPE_DETAIL_LARGE: the local-contrast blurs (RECIPES.md)"
#endif
#ifndef RECIPE_GLOW
#error "The recipe needs #define RECIPE_GLOW: the glow blur as a share of the width, 0 for none (RECIPES.md)"
#endif
#ifndef RECIPE_GRAIN_FIELDS
#error "The recipe needs #define RECIPE_GRAIN_FIELDS: how many grain noise fields it uses, 0 to 8 (RECIPES.md)"
#endif
#if RECIPE_GRAIN_FIELDS < 0 || RECIPE_GRAIN_FIELDS > 8
#error "RECIPE_GRAIN_FIELDS is 0 to 8 (RECIPES.md)"
#endif

// ---------------------------------------------------------------- optional settings
#ifndef RECIPE_GRAIN_DETAIL
#define RECIPE_GRAIN_DETAIL float3(0.0f)          // no local-detail map
#endif
#ifndef RECIPE_GRAIN_MASK_BLUR
#define RECIPE_GRAIN_MASK_BLUR 0.0f               // the mask unsmoothed
#endif

// How many SLIDER lines the recipe has (each took a number from __COUNTER__); Clicky checks it against its reading.
constant int RECIPE_SLIDER_COUNT = __COUNTER__;

// The recipe's settings, for the engine (read once, after compiling). Order: RecipeSettings in Recipe.swift.
kernel void recipe_settings(device float* out [[buffer(0)]], uint id [[thread_position_in_grid]]) {
    if (id != 0) return;
    float3 d = RECIPE_GRAIN_DETAIL;
    out[0] = RECIPE_EV;           out[1] = RECIPE_AMBIENCE;
    out[2] = RECIPE_DETAIL_SMALL; out[3] = RECIPE_DETAIL_LARGE;   out[4] = RECIPE_GLOW;
    out[5] = float(RECIPE_GRAIN_FIELDS);
    out[6] = d.x;                 out[7] = d.y;                   out[8] = d.z;
    out[9] = RECIPE_GRAIN_MASK_BLUR;
    out[10] = float(RECIPE_SLIDER_COUNT);
}

// The grain fields' sizes for these slider values (px at 4000 px wide).
kernel void recipe_grain_sizes(device float* out [[buffer(0)]], constant Sliders& S [[buffer(1)]],
                               uint id [[thread_position_in_grid]]) {
    if (id != 0) return;
    Sliders s = S;
    for (int i = 0; i < RECIPE_GRAIN_FIELDS; ++i) out[i] = recipe_grain_size(i, s);
}

struct InputUniforms {
    float4 m0, m1, m2;   // rows of the 3x3 on the linear input (white balance); w unused
    float scale;         // exposure
    float pad0, pad1, pad2;
};

struct CameraUniforms {
    float2 srcOrigin;    // normalised camera-texture coordinate of output pixel (0, 0)'s corner
    float2 srcStep;      // normalised camera-texture step per output pixel
    float inScale;       // 2^ev on top of the calibrated linearisation
    float isP3;          // 1: frames are Display P3, convert to sRGB primaries
    float pad0, pad1;
};

// Grain works on a band of rows of the full image: origin = (0, first global row of the band's texture).
struct NoiseParams { uint s0; uint s1; int originX; int originY; };
struct GrainParams {
    int originY; int rowStart; int rowEnd; int count;   // the band; how many fields
    float sign; float pad0; float pad1; float pad2;     // +1 adds the grain, -1 takes a known grain out
    float coef[8];                                      // blurred noise -> field of RMS 1 (4000 px reference)
    float rms1px[8];
};
struct PresentParams { int rotation; int mirror; float2 scale; float2 offset; float2 pad2; };

// ---------------------------------------------------------------- 1. tone and colour (recipe_color)
inline float4 color_at(float3 rgb, constant InputUniforms& U, constant Sliders& S) {
    Sliders s = S;
    return recipe_color(float3(dot(U.m0.xyz, rgb), dot(U.m1.xyz, rgb), dot(U.m2.xyz, rgb)) * U.scale, s);
}

// Final render: scene-linear input (the decoded RAW) -> the working colour, and its detail channel alone.
kernel void color_linear(texture2d<float, access::read> src [[texture(0)]],
                         texture2d<float, access::write> work [[texture(1)]],
                         texture2d<float, access::write> detail [[texture(2)]],
                         constant InputUniforms& U [[buffer(0)]],
                         constant Sliders& S [[buffer(1)]],
                         uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= work.get_width() || gid.y >= work.get_height()) return;
    float4 c = color_at(src.read(gid).rgb, U, S);
    work.write(c, gid);
    detail.write(float4(c.w), gid);
}

// Viewfinder: camera frame (display-encoded) -> per-channel calibrated linearisation -> the same.
kernel void color_camera(texture2d<float, access::sample> cam [[texture(0)]],
                         texture2d<float, access::write> work [[texture(1)]],
                         texture2d<float, access::write> detail [[texture(2)]],
                         constant InputUniforms& U [[buffer(0)]],
                         constant CameraUniforms& K [[buffer(1)]],
                         device const float* lin [[buffer(2)]],        // 3 x 256: code value -> scene-linear at ev 0
                         constant Sliders& S [[buffer(3)]],
                         uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= work.get_width() || gid.y >= work.get_height()) return;
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 uv = K.srcOrigin + (float2(gid) + 0.5f) * K.srcStep;
    float3 v = clamp(cam.sample(s, uv).rgb, 0.0f, 1.0f) * 255.0f;
    float3 x;
    for (int c = 0; c < 3; ++c) {
        int i = min(int(floor(v[c])), 254);
        x[c] = mix(lin[c * 256 + i], lin[c * 256 + i + 1], v[c] - float(i));
    }
    if (K.isP3 > 0.5f) {   // Display P3 -> sRGB primaries
        x = float3( 1.224745272625592f * x.r - 0.22490439230849202f * x.g,
                   -0.04205796763420986f * x.r + 1.0420809495808818f * x.g,
                   -0.01964226961470459f * x.r - 0.07865485744194026f * x.g + 1.0985371987790218f * x.b);
    }
    float4 c = color_at(x * K.inScale, U, S);
    work.write(c, gid);
    detail.write(float4(c.w), gid);
}

// ---------------------------------------------------------------- separable Gaussian (cv2.GaussianBlur, reflect-101)
inline int reflect101(int i, int n) {
    if (n == 1) return 0;
    while (i < 0 || i >= n) { i = i < 0 ? -i : 2 * (n - 1) - i; }
    return i;
}

// Tiled separable Gaussian along rows, written transposed: two passes (rows, then the transposed rows = columns)
// blur both axes and land back in the original orientation. Each threadgroup of 256 threads loads its 256 pixels
// plus the kernel's reach into threadgroup memory once; the taps then read on-chip memory instead of the texture.
// Same weights, tap order and reflect-101 borders as cv2.GaussianBlur, so the same result.
#define BLUR_TG 256
kernel void blur_rows1(texture2d<float, access::read> src [[texture(0)]],
                       texture2d<float, access::write> dst [[texture(1)]],
                       device const float* w [[buffer(0)]],
                       constant int& radius [[buffer(1)]],
                       threadgroup float* tile [[threadgroup(0)]],
                       uint2 tg [[threadgroup_position_in_grid]],
                       uint lid [[thread_index_in_threadgroup]]) {
    int W = src.get_width();
    int y = int(tg.y), x0 = int(tg.x) * BLUR_TG, n = BLUR_TG + 2 * radius;
    for (int i = int(lid); i < n; i += BLUR_TG) tile[i] = src.read(uint2(reflect101(x0 - radius + i, W), uint(y))).x;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    int x = x0 + int(lid);
    if (x >= W) return;
    float acc = 0.0f;
    for (int k = 0; k <= 2 * radius; ++k) acc += w[k] * tile[int(lid) + k];
    dst.write(float4(acc), uint2(uint(y), uint(x)));
}

kernel void blur_rows4(texture2d<float, access::read> src [[texture(0)]],
                       texture2d<float, access::write> dst [[texture(1)]],
                       device const float* w [[buffer(0)]],
                       constant int& radius [[buffer(1)]],
                       threadgroup half4* tile [[threadgroup(0)]],      // half: the 4-channel blurs read half-float textures
                       uint2 tg [[threadgroup_position_in_grid]],
                       uint lid [[thread_index_in_threadgroup]]) {
    int W = src.get_width();
    int y = int(tg.y), x0 = int(tg.x) * BLUR_TG, n = BLUR_TG + 2 * radius;
    for (int i = int(lid); i < n; i += BLUR_TG) tile[i] = half4(src.read(uint2(reflect101(x0 - radius + i, W), uint(y))));
    threadgroup_barrier(mem_flags::mem_threadgroup);
    int x = x0 + int(lid);
    if (x >= W) return;
    float4 acc = 0.0f;
    for (int k = 0; k <= 2 * radius; ++k) acc += w[k] * float4(tile[int(lid) + k]);
    dst.write(acc, uint2(uint(y), uint(x)));
}

// ---------------------------------------------------------------- 2. local contrast (recipe_detail), glow source
kernel void detail(texture2d<float, access::read> work [[texture(0)]],
                   texture2d<float, access::read> small [[texture(1)]],
                   texture2d<float, access::read> large [[texture(2)]],
                   texture2d<float, access::write> rgb [[texture(3)]],
                   texture2d<float, access::write> glowSrc [[texture(4)]],
                   constant Sliders& S [[buffer(0)]],
                   uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= rgb.get_width() || gid.y >= rgb.get_height()) return;
    Sliders s = S;
    float3 l = recipe_detail(work.read(gid), small.read(gid).x, large.read(gid).x, s);
    rgb.write(float4(l, 1.0f), gid);
    glowSrc.write(float4(recipe_glow_source(l, s), 1.0f), gid);
}

// ---------------------------------------------------------------- 3. the output pixel (recipe_finish); grain maps
// What the grain maps start from: the finished pixel's luma (for the local detail) and recipe_grain_mask.
static inline void write_map_sources(float3 e, Sliders s, texture2d<float, access::write> ytex,
                                     texture2d<float, access::write> mask0, uint2 gid) {
    ytex.write(float4(dot(e, KAPPA)), gid);
    mask0.write(float4(recipe_grain_mask(e, s)), gid);
}

kernel void finish(texture2d<float, access::read> rgb [[texture(0)]],
                   texture2d<float, access::read> glow [[texture(1)]],
                   texture2d<float, access::write> enc [[texture(2)]],
                   texture2d<float, access::write> ytex [[texture(3)]],
                   texture2d<float, access::write> mask0 [[texture(4)]],
                   constant Sliders& S [[buffer(0)]],
                   uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= enc.get_width() || gid.y >= enc.get_height()) return;
    Sliders s = S;
    float3 e = recipe_finish(rgb.read(gid).xyz, glow.read(gid).xyz, s);
    enc.write(float4(e, 1.0f), gid);
    write_map_sources(e, s, ytex, mask0, gid);
}

// The same from an image that is already finished: a JPEG, for new grain once its RAW is gone.
kernel void encoded_maps(texture2d<float, access::read> enc [[texture(0)]],
                         texture2d<float, access::write> ytex [[texture(1)]],
                         texture2d<float, access::write> mask0 [[texture(2)]],
                         constant Sliders& S [[buffer(0)]],
                         uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= enc.get_width() || gid.y >= enc.get_height()) return;
    write_map_sources(clamp(enc.read(gid).xyz, 0.0f, 1.0f), S, ytex, mask0, gid);
}

// Band processing: the band's exact rows into the whole image, and rows of a full input into a band.
kernel void store_rows(texture2d<float, access::read> encS [[texture(0)]],
                       texture2d<float, access::read> mapsS [[texture(1)]],
                       texture2d<float, access::write> enc [[texture(2)]],
                       texture2d<float, access::write> maps [[texture(3)]],
                       constant int2& rows [[buffer(0)]],          // (first row in the band texture, first global row)
                       uint2 gid [[thread_position_in_grid]]) {
    uint2 src = uint2(gid.x, gid.y + uint(rows.x)), dst = uint2(gid.x, gid.y + uint(rows.y));
    if (src.x >= encS.get_width() || src.y >= encS.get_height() || dst.y >= enc.get_height()) return;
    enc.write(encS.read(src), dst);
    maps.write(mapsS.read(src), dst);
}

kernel void copy_band(texture2d<float, access::read> src [[texture(0)]],
                      texture2d<float, access::write> dst [[texture(1)]],
                      constant int& offset [[buffer(0)]],
                      uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    dst.write(src.read(uint2(gid.x, gid.y + uint(offset))), gid);
}

// ---------------------------------------------------------------- grain maps: local detail and the smoothed mask
kernel void band_sq(texture2d<float, access::read> b15 [[texture(0)]],
                    texture2d<float, access::read> b6 [[texture(1)]],
                    texture2d<float, access::write> d2 [[texture(2)]],
                    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= d2.get_width() || gid.y >= d2.get_height()) return;
    float d = b15.read(gid).x - b6.read(gid).x;
    d2.write(float4(d * d), gid);
}

// maps = (local detail, mask): detail is the RMS of the luma's band-pass (sqrt of its smoothed square), 0 without one.
kernel void grain_maps(texture2d<float, access::read> ed2 [[texture(0)]],
                       texture2d<float, access::read> emask [[texture(1)]],
                       texture2d<float, access::write> maps [[texture(2)]],
                       constant int& hasDetail [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= maps.get_width() || gid.y >= maps.get_height()) return;
    float detail = hasDetail ? sqrt(max(ed2.read(gid).x, 0.0f)) : 0.0f;
    maps.write(float4(detail, emask.read(gid).x, 0.0f, 0.0f), gid);
}

// ---------------------------------------------------------------- 4. grain
inline uint hash32(uint x) {          // lowbias32
    x ^= x >> 16; x *= 0x7feb352du; x ^= x >> 15; x *= 0x846ca68bu; x ^= x >> 16;
    return x;
}
inline float gauss_noise(int x, int y, uint s0, uint s1) {   // white N(0, 1)
    uint h1 = hash32(uint(x) ^ hash32(uint(y) ^ hash32(s0 ^ hash32(s1))));
    uint h2 = hash32(h1 ^ 0x68e31da4u);
    float u1 = (float(h1 >> 8) + 0.5f) * (1.0f / 16777216.0f);
    float u2 = float(h2 >> 8) * (1.0f / 16777216.0f);
    return sqrt(-2.0f * log(u1)) * cos(TWO_PI * u2);
}

// White noise, N(0, 1) per pixel at global coordinates (so bands and the viewfinder draw the same field).
// Blurred afterwards with the tiled blur (exactly cv2.GaussianBlur of a stored noise field) or MPS (viewfinder).
kernel void noise_fill(texture2d<float, access::write> dst [[texture(0)]],
                       constant NoiseParams& P [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    dst.write(float4(gauss_noise(int(gid.x) + P.originX, int(gid.y) + P.originY, P.s0, P.s1)), gid);
}

// The recipe's grain on the band's exact rows [rowStart, rowEnd). enc sets the grain (its tone); img is what it goes
// on (normally the same image; for taking a known grain out of a JPEG, the grained one).
kernel void grain_apply(texture2d<float, access::read> enc [[texture(0)]],
                        texture2d<float, access::read> maps [[texture(1)]],
                        texture2d<float, access::write> out [[texture(2)]],
                        texture2d<float, access::read> img [[texture(3)]],
                        array<texture2d<float, access::read>, 8> fields [[texture(4)]],
                        constant GrainParams& P [[buffer(0)]],
                        constant Sliders& S [[buffer(1)]],
                        uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= fields[0].get_width() || int(gid.y) < P.rowStart || int(gid.y) >= P.rowEnd) return;
    uint2 g2 = uint2(gid.x, uint(int(gid.y) + P.originY));
    if (g2.y >= out.get_height()) return;
    Grain g;
    g.e = enc.read(g2).xyz;
    float2 m = maps.read(g2).xy;
    g.detail = m.x;
    g.mask = m.y;
    for (int i = 0; i < 8; ++i) {
        g.noise[i] = i < P.count ? P.coef[i] * fields[i].read(gid).x : 0.0f;
        g.rms1px[i] = P.rms1px[i];
    }
    Sliders s = S;
    float3 G = recipe_grain(g, s);
    out.write(float4(clamp(img.read(g2).xyz + P.sign * G, 0.0f, 1.0f), 1.0f), g2);
}

kernel void copy_rgb(texture2d<float, access::read> src [[texture(0)]],
                     texture2d<float, access::write> dst [[texture(1)]],
                     uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    dst.write(float4(src.read(gid).xyz, 1.0f), gid);
}

// ---------------------------------------------------------------- viewfinder: upright, aspect-fill into the drawable
kernel void present(texture2d<float, access::sample> src [[texture(0)]],
                    texture2d<float, access::write> dst [[texture(1)]],
                    constant PresentParams& P [[buffer(0)]],
                    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    constexpr sampler s(coord::normalized, address::clamp_to_zero, filter::linear);
    float2 p = (float2(gid) + 0.5f) / float2(dst.get_width(), dst.get_height());   // 0..1 in the view
    p = (p - P.offset) / P.scale;                                                    // 0..1 in the image (upright)
    if (any(p < 0.0f) || any(p > 1.0f)) { dst.write(float4(0.0f, 0.0f, 0.0f, 1.0f), gid); return; }
    if (P.mirror != 0) p.x = 1.0f - p.x;                                             // the selfie view, like a mirror
    float2 q;   // upright -> sensor coordinates
    switch (P.rotation) {
        case 90:  q = float2(p.y, 1.0f - p.x); break;
        case 180: q = float2(1.0f - p.x, 1.0f - p.y); break;
        case 270: q = float2(1.0f - p.y, p.x); break;
        default:  q = p; break;
    }
    dst.write(float4(src.sample(s, q).rgb, 1.0f), gid);
}
