// Mono: a black-and-white recipe for Clicky, and the smallest complete one (RECIPES.md explains each part).
// A filmic curve on luminance, gentle local contrast, a little glow on highlights, and strong grain.

// ---------------------------------------------------------------- settings
#define RECIPE_EV           -0.833f   // default exposure in EV: puts a scene's middle tones near 0.18
#define RECIPE_AMBIENCE      0.0f     // white balance as shot
#define RECIPE_DETAIL_SMALL  1.5f     // local contrast: two blurs of the tone (sigma in px at 4000 px wide)
#define RECIPE_DETAIL_LARGE  12.0f
#define RECIPE_GLOW          0.004f   // glow blur: 0.4% of the photo's width
#define RECIPE_GRAIN_FIELDS  1        // one grain noise field

// ---------------------------------------------------------------- sliders (the review screen's, for each photo)
SLIDER(exposure, "Exposure", -2.0, 2.0, 0.0, "EV")
SLIDER(contrast, "Contrast", 0, 200, 100, "%")
GRAIN_SLIDER(grain, "Grain", 0, 200, 100, "%")
GRAIN_SLIDER(grainSize, "Grain size", 50, 200, 100, "%")

// ---------------------------------------------------------------- the seven functions Clicky calls
// 1. Tone: scene luminance through a film-like curve, as an encoded grey (0..1); local contrast works on it too.
float4 recipe_color(float3 x, Sliders s) {
    float y = max(dot(x, float3(0.30f, 0.59f, 0.11f)), 0.0f);    // a panchromatic film's mix of red, green and blue
    y *= exp2(s[exposure]);
    float t = y / (y + 0.18f);                                    // shoulder: mid-grey (0.18) lands at 0.5
    t = clamp(mix(t, t * t * (3.0f - 2.0f * t), s[contrast] / 100.0f), 0.0f, 1.0f);   // S-curve, as the slider says
    return float4(t, t, t, t);
}

// 2. Local contrast on the tone, then display-linear grey.
float3 recipe_detail(float4 c, float small, float large, Sliders s) {
    float t = clamp(c.w + 0.5f * (small - large), 0.0f, 1.0f);
    return float3(eotf(t));
}

// 3. What glows: the brightest half of the tones.
float3 recipe_glow_source(float3 rgb, Sliders s) {
    return ramp(rgb.g, 0.5f, 1.0f) * rgb;
}

// 4. The output pixel: glow added, sRGB-encoded.
float3 recipe_finish(float3 rgb, float3 glow, Sliders s) {
    return oetf3(clamp(rgb + 0.25f * glow, 0.0f, 1.0f));
}

// 5. No mask: the grain is the same everywhere.
float recipe_grain_mask(float3 e, Sliders s) {
    return 0.0f;
}

// 6. The one grain field: 1 px at 4000 px wide, times the Grain size slider.
float recipe_grain_size(int i, Sliders s) {
    return 1.0f * s[grainSize] / 100.0f;
}

// 7. The grain: that field, strongest in the mid-tones (in 8-bit levels), times the Grain slider.
float3 recipe_grain(Grain g, Sliders s) {
    float y = g.e.g;                                          // grey: any channel is the tone
    float levels = (2.4f + 25.6f * y * (1.0f - y)) * s[grain] / 100.0f;
    return float3(levels / 255.0f * g.noise[0]);
}
