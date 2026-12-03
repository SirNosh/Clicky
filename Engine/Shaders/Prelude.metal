// Clicky's shader prelude: compiled in front of every recipe, so recipes can use these helpers.
// A recipe is compiled as: Prelude.metal + the recipe + Pipeline.metal (see RECIPES.md).

#include <metal_stdlib>
using namespace metal;

constant float3 KAPPA = float3(0.2126f, 0.7152f, 0.0722f);     // Rec. 709 / sRGB luma weights
constant float TWO_PI = 6.283185307179586f;
constant float RAD2DEG = 57.29577951308232f;
constant float DEG2RAD = 0.017453292519943295f;

// ---------------------------------------------------------------- sRGB transfer
// eotf: encoded sRGB (0..1) -> linear. oetf: linear -> encoded sRGB.
inline float eotf(float v) { return v <= 0.04045f ? v / 12.92f : pow((v + 0.055f) / 1.055f, 2.4f); }
inline float oetf(float v) { v = max(v, 0.0f); return v <= 0.0031308f ? 12.92f * v : 1.055f * pow(v, 1.0f / 2.4f) - 0.055f; }
inline float3 eotf3(float3 v) { return float3(eotf(v.r), eotf(v.g), eotf(v.b)); }
inline float3 oetf3(float3 v) { return float3(oetf(v.r), oetf(v.g), oetf(v.b)); }

// ---------------------------------------------------------------- Oklab (linear sRGB <-> Oklab L, a, b)
inline float cbrt_signed(float x) {          // real cube root, negative for negative x
    float a = fabs(x);
    if (a == 0.0f) return 0.0f;
    float y = pow(a, 1.0f / 3.0f);
    y -= (y * y * y - a) / (3.0f * y * y);    // one Newton step: full float precision
    return copysign(y, x);
}

inline float3 lin_to_oklab(float3 c) {
    float l = 0.4122214708f * c.r + 0.5363325363f * c.g + 0.0514459929f * c.b;
    float m = 0.2119034982f * c.r + 0.6806995451f * c.g + 0.1073969566f * c.b;
    float s = 0.0883024619f * c.r + 0.2817188376f * c.g + 0.6299787005f * c.b;
    l = cbrt_signed(l); m = cbrt_signed(m); s = cbrt_signed(s);
    return float3(0.2104542553f * l + 0.7936177850f * m - 0.0040720468f * s,
                  1.9779984951f * l - 2.4285922050f * m + 0.4505937099f * s,
                  0.0259040371f * l + 0.7827717662f * m - 0.8086757660f * s);
}

inline float3 oklab_to_lin(float3 c) {
    float l = 0.9999999984505196f * c.x + 0.3963377921737678f * c.y + 0.21580375806075877f * c.z;
    float m = 1.0000000088817607f * c.x - 0.10556134232365633f * c.y - 0.0638541747717059f * c.z;
    float s = 1.0000000546724108f * c.x - 0.08948418209496574f * c.y - 1.2914855378640917f * c.z;
    l = l * l * l; m = m * m * m; s = s * s * s;
    return float3( 4.076741661347994f * l - 3.3077115904081933f * m + 0.23096992872942793f * s,
                  -1.2684380040921763f * l + 2.6097574006633715f * m - 0.3413193963102196f * s,
                  -0.004196086541837074f * l - 0.7034186144594495f * m + 1.7076147009309446f * s);
}

// ---------------------------------------------------------------- small helpers
inline float hue_deg(float a, float b) {                 // hue angle of (a, b) in degrees, 0..360
    float h = atan2(b, a) * RAD2DEG;
    if (h < 0.0f) h += 360.0f;
    if (h >= 360.0f) h -= 360.0f;
    return h;
}
inline float ramp(float x, float lo, float hi) { return clamp((x - lo) / (hi - lo), 0.0f, 1.0f); }
inline float hue_window(float h, float lo, float hi) {    // raised-cosine window, 1 in the middle of lo..hi
    float t = (h - lo) / (hi - lo);
    return (t > 0.0f && t < 1.0f) ? 0.5f * (1.0f - cos(TWO_PI * t)) : 0.0f;
}

// ---------------------------------------------------------------- sliders
// A recipe's sliders are the adjustments the review screen offers for each photo. The recipe declares them, one per
// line, before its functions (up to 8; Clicky reads these lines for the screen, the compiler for the code):
//   SLIDER(name, "Label", min, max, default, "unit")         changes the look: the photo develops again from its RAW
//   GRAIN_SLIDER(name, "Label", min, max, default, "unit")   changes only the grain: quick, works once the RAW is gone
// Its functions read them as s[name]. The viewfinder and new photos use the defaults.
#define SLIDER(name, ...) constant int name = __COUNTER__;
#define GRAIN_SLIDER(name, ...) constant int name = __COUNTER__;
struct Sliders {
    float v[8];
    float operator[](int i) const { return v[i]; }
};

// ---------------------------------------------------------------- grain
// What recipe_grain gets for each pixel.
struct Grain {
    float3 e;              // the finished pixel (encoded sRGB, 0..1) the grain goes on
    float detail;          // local detail: RMS of the luma's band-pass (RECIPE_GRAIN_DETAIL); 0 without it
    float mask;            // recipe_grain_mask, smoothed over RECIPE_GRAIN_MASK_BLUR
    float noise[8];        // the noise fields at this pixel: field i is recipe_grain_size(i) big, RMS 1 at 4000 px wide
    float rms1px[8];       // each field's RMS after a further 1 px blur: how strong it shows (to balance sizes)
};
