# Writing a recipe for Clicky

A **recipe** is a look: everything Clicky does to turn a RAW photo into the finished picture, grain included, and the
sliders the review screen offers for each photo. The camera side (focus, metering, white balance, decoding the RAW)
is Clicky's; the look is the recipe's. Clicky ships with **NOSH's Recipe**
([`Recipes/NOSH's.metal`](Recipes/NOSH's.metal)), and you can import your own.

A recipe is **one file in Metal Shading Language**, Apple's GPU language (close to C++). Clicky compiles it on the
iPhone, so it runs on the GPU: in the live viewfinder 30 times a second, and on the full RAW after every photo (up to
48 megapixels). The file's name plus "Recipe" is its name in the app: `Sunset.metal` becomes **Sunset Recipe**.

## Make one with an LLM

1. Give the LLM this guide and one example: [`Examples/Mono.metal`](Examples/Mono.metal) (short) or
   [`Recipes/NOSH's.metal`](Recipes/NOSH's.metal) (the full one).
2. Describe the look and the sliders you want, and ask for the file:

   > Following RECIPES.md, write a Clicky recipe: warm, faded, low-contrast colour like expired portrait film,
   > lifted blacks, a soft red halation around highlights, fine grain. Sliders: Exposure, Fade, Halation, Grain,
   > Grain size. Reply with the complete .metal file only.

3. Save the reply as `YourName.metal` (the name becomes "YourName Recipe").
4. Optional, on a Mac with Xcode: from this folder, `swift run -c release clicky check YourName.metal` compiles it and
   prints its settings and sliders, and `swift run -c release clicky render photo.dng out.jpg --recipe YourName.metal`
   develops a DNG with it (`--set fade=40,grain=150` tries slider values).
5. On the iPhone: AirDrop the file or save it to Files (iCloud Drive works), then in Clicky tap the recipe button
   (bottom right) › **Import Recipe**. If it doesn't compile, Clicky shows the compiler's message, with line numbers
   in your file: paste it back to the LLM.

A photo keeps its recipe: it is developed, and adjusted later, with the exact recipe it was taken with. Importing a
newer file with the same name changes the recipe for new photos only.

## What happens to a photo

```
RAW (or, in the viewfinder, the camera's live frame)
 │  Clicky: decode, white balance (pulled toward daylight by RECIPE_AMBIENCE), exposure (RECIPE_EV + the dial)
 ▼
x: scene-linear RGB
 │  1. recipe_color(x, s)                 -> your working colour (.xyz) and the value local contrast uses (.w)
 │     Clicky blurs .w at RECIPE_DETAIL_SMALL and RECIPE_DETAIL_LARGE
 │  2. recipe_detail(c, small, large, s)  -> display-linear RGB
 │  3. recipe_glow_source(rgb, s)         -> what glows; Clicky blurs it at RECIPE_GLOW x the photo's width
 │  4. recipe_finish(rgb, glow, s)        -> the finished pixel, sRGB-encoded, 0..1
 ▼
 │  Clicky: the grain's inputs: RECIPE_GRAIN_FIELDS noise fields, field i 6. recipe_grain_size(i, s) big;
 │          the local detail (RECIPE_GRAIN_DETAIL); 5. recipe_grain_mask(e, s), smoothed (RECIPE_GRAIN_MASK_BLUR)
 │  7. recipe_grain(g, s)                 -> the grain, added to the finished pixel
 ▼
JPEG (8-bit sRGB, quality 95) -> Photos
```

`s` holds the sliders: their defaults in the viewfinder and for a new photo, the review screen's values afterwards.
The viewfinder runs the same functions on the camera's live video, so what you see is the recipe.

## Settings

`#define` them at the top of the file. They are floats (write `2.0f`, not `2`), except `RECIPE_GRAIN_FIELDS`.

| Setting | | Meaning | NOSH's |
| --- | --- | --- | --- |
| `RECIPE_EV` | required | Default exposure in EV; the exposure dial adds to it. At 0, a normally exposed scene's middle tones reach `x` at about 0.3; −0.833 brings them to about 0.18, the classic mid-grey. | −0.833 |
| `RECIPE_AMBIENCE` | required | White balance: 0 keeps the camera's as-shot white balance, 1 is daylight balance (warm light stays warm). | 0.054 |
| `RECIPE_DETAIL_SMALL`, `RECIPE_DETAIL_LARGE` | required | The two blurs for local contrast: Gaussian sigma in pixels at 4000 px wide (Clicky scales them with the photo). 0: no blur. | 2, 8 |
| `RECIPE_GLOW` | required | The glow blur's sigma, as a share of the photo's width. 0: no blur. | 0.006 |
| `RECIPE_GRAIN_FIELDS` | required | How many noise fields the grain uses, 0 to 8 (an integer). 0: no grain. | 8 |
| `RECIPE_GRAIN_DETAIL` | optional | `float3(fine, coarse, smooth)`: the local-detail map `g.detail`, the RMS of the finished luma's band-pass between blurs of `fine` and `coarse`, averaged over `smooth` (px at 4000 px wide). Off by default. | (1.5, 6, 10) |
| `RECIPE_GRAIN_MASK_BLUR` | optional | How far `recipe_grain_mask` is smoothed into `g.mask` (px at 4000 px wide). 0 by default. | 10 |

## Sliders

The sliders are the adjustments the review screen shows for each photo, and they change with the recipe. Declare
them after the settings, one per line:

```metal
SLIDER(exposure, "Exposure", -2.0, 2.0, 0.0, "EV")
GRAIN_SLIDER(grain, "Grain", 0, 200, 100, "%")
```

- The name (`exposure`) is how your functions read it, `s[exposure]`, and how a photo stores it.
- Then the label, the minimum, maximum and default (plain numbers), and the unit: `"%"` shows whole percents,
  `"EV"` shows +0.3 EV, any other text is shown after the number.
- `SLIDER` changes the look: moving it develops the photo again from its RAW, so it is greyed out once the RAW is gone
  (after 7 days). `GRAIN_SLIDER` changes only the grain: it is quick, and still works on the JPEG once the RAW is
  gone. Read a `GRAIN_SLIDER` only in `recipe_grain_size` and `recipe_grain`.
- The defaults are what the viewfinder shows and new photos are taken with.
- Up to 8, each on a line of its own, at the top level of the file (not inside comments or `#if`).
- Nothing is automatic: an Exposure slider works because the recipe multiplies `x` by `exp2(s[exposure])` in
  `recipe_color`.

## The seven functions

Write all seven, with exactly these signatures (`s` is the sliders):

```metal
float4 recipe_color(float3 x, Sliders s);
float3 recipe_detail(float4 c, float small, float large, Sliders s);
float3 recipe_glow_source(float3 rgb, Sliders s);
float3 recipe_finish(float3 rgb, float3 glow, Sliders s);
float  recipe_grain_mask(float3 e, Sliders s);
float  recipe_grain_size(int i, Sliders s);
float3 recipe_grain(Grain g, Sliders s);
```

1. **`recipe_color(x, s)`**: `x` is scene-linear RGB (linear sRGB / Rec. 709 primaries) with white balance and exposure
   applied; values are 0 or more, and highlights can go well above 1. Return your working colour in `.xyz`, in any
   space you like (RGB, Oklab...), and in `.w` the single value local contrast works on (lightness, say). Tone curves,
   colour grading and film emulation go here.
2. **`recipe_detail(c, small, large, s)`**: `c` is what `recipe_color` returned; `small` and `large` are its `.w`
   blurred at the two sizes. Add local contrast (for instance `c.w + k * (small - large)`), and return display-linear
   RGB: 0..1 for in-range colours (it may overshoot).
3. **`recipe_glow_source(rgb, s)`**: `rgb` is `recipe_detail`'s result. Return the light that should glow, for instance
   only the brightest parts. Return `float3(0.0f)` for no glow.
4. **`recipe_finish(rgb, glow, s)`**: `rgb` as above; `glow` is the glow source, blurred. Return the finished pixel,
   sRGB-encoded, 0..1, for example `oetf3(clamp(rgb + 0.2f * glow, 0.0f, 1.0f))`.
5. **`recipe_grain_mask(e, s)`**: `e` is the finished pixel. Return a value (0..1) that should steer the grain locally,
   for instance where the pixel is skin; Clicky smooths it and hands it to `recipe_grain` as `g.mask`. Return `0.0f`
   if you don't need it.
6. **`recipe_grain_size(i, s)`**: the size of noise field `i` (0 to `RECIPE_GRAIN_FIELDS` − 1): a Gaussian sigma in px
   at 4000 px wide. Fine film grain is about 0.7 to 1, coarse about 2. A grain-size slider multiplies it.
7. **`recipe_grain(g, s)`**: the grain to add to the finished pixel `g.e`, in encoded units (1/255 is one 8-bit
   level). Combine the noise fields and scale them: `float3(4.0f / 255.0f * g.noise[0])` is grain of 4 levels RMS.
   The same value in all three channels makes monochrome grain; different combinations per channel, colour grain.
   Return `float3(0.0f)` for none.

### What `recipe_grain` gets

| | |
| --- | --- |
| `g.e` | the finished pixel (encoded sRGB, 0..1), what the grain goes on; its luma `dot(g.e, KAPPA)` |
| `g.noise[i]` | noise field `i` at this pixel: smooth Gaussian noise of RMS 1, `recipe_grain_size(i)` big |
| `g.rms1px[i]` | field `i`'s RMS after a further 1 px blur: how strong it shows at the pixel scale, to balance fields of different sizes |
| `g.detail` | the local detail (`RECIPE_GRAIN_DETAIL`): about 0.004 in skies, 0.03 in foliage; 0 without the setting |
| `g.mask` | `recipe_grain_mask`, smoothed |

The noise is the photo's own: the same photo always gets the same fields, which is how Clicky can take a photo's grain
out of its JPEG and put new grain on once the RAW is gone. So `recipe_grain` must depend only on what it gets, and
its grain is added to the pixel. Sizes are in px at 4000 px wide, and Clicky draws the fields for the pixel size, so
grain looks the same at any resolution: a 48 MP photo scaled down matches a 12 MP one.

## Helpers

Clicky compiles your file after a short prelude ([`Engine/Shaders/Prelude.metal`](Engine/Shaders/Prelude.metal)), so besides
Metal's standard library (`#include <metal_stdlib>` and `using namespace metal` are already there) you can use:

| Helper | |
| --- | --- |
| `KAPPA` | luma weights, `float3(0.2126, 0.7152, 0.0722)` |
| `TWO_PI`, `RAD2DEG`, `DEG2RAD` | constants |
| `eotf(v)`, `eotf3(v)` | sRGB-encoded to linear |
| `oetf(v)`, `oetf3(v)` | linear to sRGB-encoded |
| `lin_to_oklab(rgb)`, `oklab_to_lin(lab)` | linear sRGB to Oklab (L, a, b) and back |
| `hue_deg(a, b)` | hue angle of (a, b) in degrees, 0..360 |
| `ramp(x, lo, hi)` | 0 below `lo`, 1 above `hi`, straight line between |
| `hue_window(h, lo, hi)` | smooth bump: 1 in the middle of `lo..hi` degrees, 0 outside |

## Rules

- One `.metal` file. Floats only (Metal has no `double`): write numbers as `0.5f`.
- Define every required setting and all seven functions. Add any functions, constants and tables of your own.
- Tables go in `constant` arrays at program scope. NOSH's Recipe keeps its tables at the end of the file and reaches
  them through a function declared near the top, so the code reads first.
- Don't write kernels or `#include` other files, and don't reuse the names of Clicky's prelude and pipeline:
  `Sliders`, `Grain`, `SLIDER`, `GRAIN_SLIDER`, `color_at`, `color_linear`, `color_camera`, `detail`, `finish`,
  `encoded_maps`, `write_map_sources`, `store_rows`, `copy_band`, `band_sq`, `grain_maps`, `noise_fill`,
  `grain_apply`, `copy_rgb`, `present`, `recipe_settings`, `recipe_grain_sizes`, `blur_rows1`, `blur_rows4`,
  `reflect101`, `hash32`, `gauss_noise`, `cbrt_signed`, `InputUniforms`, `CameraUniforms`, `NoiseParams`, `GrainParams`,
  `PresentParams`, `BLUR_TG`, `RECIPE_SLIDER_COUNT`.
- Keep it fast: it runs for every pixel of the viewfinder 30 times a second, and for every pixel of a 48 MP photo.
  A few dozen operations and table lookups per pixel are fine; don't loop over neighbouring pixels (blurs are
  Clicky's job, through the settings).
- Return finite numbers; `recipe_finish` returns 0..1.

## The two examples

- [`Examples/Mono.metal`](Examples/Mono.metal): black and white, the smallest complete recipe. A film-like curve on
  luminance, gentle local contrast, a little glow, and grain from one noise field. Sliders: Exposure, Contrast, Grain,
  Grain size.
- [`Recipes/NOSH's.metal`](Recipes/NOSH's.metal): NOSH's Recipe, "Cool Natural Cine". Natural colour leaning cool in
  the shadows, a cinematic S-curve, colour tables fitted from measurements, microcontrast, highlight glow, and film
  grain from eight noise fields: a fine and a coarse field, and in busy detail colour-layer fields mixed by the
  pixel's colour, livelier in detail and plain on skin. Sliders: Exposure, Grain, Grain size. The tables at the end
  of the file are generated data; everything above them is written by hand.
