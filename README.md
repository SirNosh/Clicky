# Clicky

**An iPhone ProRAW camera where the look is yours.** In Clicky, a look is a **recipe**: one small, editable text
file that runs on the GPU. Write a recipe, change one, or have an LLM make one, and import it into the app. The
viewfinder shows it live, and every photo is developed from its RAW with it.

Clicky ships with one recipe, **NOSH's Recipe**, as a starting point. The point is bringing your own:

- tweak NOSH's Recipe;
- start from the black-and-white example;
- or describe a look in words and import the file an LLM writes.

[RECIPES.md](RECIPES.md) is the complete guide.

## Bring your own recipe

This is the heart of Clicky. A recipe decides everything about how a photo looks:

- tone curve, colour and contrast;
- local contrast and glow;
- film grain;
- the sliders you get for each photo afterwards.

Clicky handles the camera, the RAW decode and the heavy lifting (blurs, noise, memory, the JPEG), so a recipe is only
the look: a few settings, up to 8 sliders, and seven short functions. It's written in Metal, Apple's GPU language,
which is close to C++.

**Make one with an LLM.** Give the LLM [RECIPES.md](RECIPES.md) and one of the examples, then describe the look you
want:

> Following RECIPES.md, write a Clicky recipe: warm, faded, low-contrast colour like expired portrait film, lifted
> blacks, a soft red halation around highlights, fine grain. Sliders: Exposure, Fade, Halation, Grain, Grain size.
> Reply with the complete .metal file only.

Save the reply as `Faded.metal`; the file's name becomes the recipe's name, **Faded Recipe**.

**Modify an existing one.**

1. Copy [`Recipes/NOSH's.metal`](Recipes/NOSH's.metal) or [`Examples/Mono.metal`](Examples/Mono.metal) and give it a
   new name.
2. Change what you like. The numbers at the top are the place to start:
   - exposure (`RECIPE_EV`), white balance (`RECIPE_AMBIENCE`), the glow's size (`RECIPE_GLOW`);
   - in NOSH's Recipe, `CONTRAST`, `SATURATION`, `MICRO` (microcontrast), `GLOW_GAIN` and the grain's settings.
3. Go further if you want: new sliders, a different tone curve, colour grain instead of monochrome. The functions are
   commented.

**Import it.**

1. Get the file onto the iPhone: AirDrop it, or save it to Files (iCloud Drive works).
2. In Clicky, tap the recipe button (bottom right) › **Import Recipe**.
3. Clicky compiles the recipe on the phone and switches to it. If the recipe has a mistake, Clicky shows the
   compiler's message with line numbers in your file: fix it, or paste the message back to the LLM.

**Switch any time.** The recipe button lists the built-in recipe and every one you've imported. A photo keeps its
recipe: it is developed, and adjusted later, with the exact recipe it was taken with. Importing a newer file with the
same name changes that recipe for new photos only.

**Try it on a Mac first (optional).** From this folder:

- `swift run -c release clicky check Faded.metal` compiles the recipe and prints its settings and sliders.
- `swift run -c release clicky render photo.dng out.jpg --recipe Faded.metal` develops a DNG with it.

**Share it.** A recipe is a plain text file, so it can go anywhere: a gist, a repository, a message.

The two examples:

- [`Examples/Mono.metal`](Examples/Mono.metal): black and white, the smallest complete recipe (about 60 lines).
  Sliders: Exposure, Contrast, Grain, Grain size.
- [`Recipes/NOSH's.metal`](Recipes/NOSH's.metal): the built-in colour look, "Cool Natural Cine". Natural colour leaning
  cool in the shadows, a gentle cinematic S-curve, fine microcontrast, a soft glow around highlights, and film grain
  that is livelier in detail and gentler on skin. Sliders: Exposure, Grain, Grain size.

## The camera

- **ProRAW at full resolution.** All three back cameras shoot at their native 48 MP. The main camera also has 35 and
  50 mm frame lines.
- **Selfie camera.** It supports Center Stage's zoom out, landscape selfies and Auto framing.
- **The recipe runs on the GPU,** live in the viewfinder and on the full RAW. A 48 MP photo develops in about 3–5 s
  on a cool iPhone 17 Pro. The viewfinder holds its last frame meanwhile, leaving the GPU to the photo.
- **Adjust photos afterwards.** Each photo can be adjusted with its recipe's sliders.

## Requirements

- **iPhone:** a ProRAW model on iOS 18 or later. Clicky was built for and tested on iPhone 17 Pro (iOS 27). Other
  ProRAW iPhones should work at their own cameras' resolutions, but haven't been tried.
- **Mac:** Xcode 16 or later.
- **Apple ID:** a free one works.

## Build and run

1. **Prepare the iPhone.** Connect it by cable and turn on Developer Mode (Settings › Privacy & Security ›
   Developer Mode). The setting appears after the first connection to Xcode.
2. **Set up signing.** Copy `Config/Signing.example.xcconfig` to `Config/Signing.xcconfig`. Set your Apple team ID
   and a bundle identifier of your own. Your team ID is in Xcode › Settings › Accounts. `Signing.xcconfig` is ignored
   by git, so your team stays out of the repository.
3. **Run.** Open `Clicky.xcodeproj`, choose your iPhone and press Run.
   - The first time, iOS asks you to trust the developer: Settings › General › VPN & Device Management › your Apple
     ID › Trust.
   - With a free Apple ID the app stops opening after 7 days. Run it again from Xcode to reinstall; photos and
     recipes stay.

The engine is a local Swift package (`Package.swift`) that the Xcode project links, so there is nothing else to install.

## Using Clicky

- **Focal lengths** (bottom of the viewfinder):
  - 13, 24 and 100 mm are the three cameras (0.5×, 1×, 4×), each at its native resolution.
  - 35 and 50 mm keep the main camera's view and draw frame lines (the area outside is dimmed). The photo is that
    centre, cut from 48 MP (22 and 11 MP) and developed as a photo of its own, so grain and glow keep their size
    relative to the frame.
  - The MP chip at the top shows the photo's size and switches between 48 and 12 MP.
- **Selfie camera** (the flip button after the focal lengths):
  - It shoots 12 MP ProRAW, mirrored as the viewfinder shows it. The DNG is marked mirrored, so other apps show it
    the same way.
  - With Center Stage (iPhone 17), zoom out widens the frame, and rotate takes a landscape selfie with the phone
    upright.
  - Auto lets the camera do both when more people are in the frame. A tap holds your choice until the camera's
    suggestion changes.
- **Recipe** (bottom right): the recipe new photos are taken with. Tap it to pick another or import one.
- **Exposure**: the EV slider, on top of the recipe's own exposure. The camera keeps auto-exposing underneath.
- **White balance**: Auto, presets, or Kelvin and tint. The recipe can pull it toward daylight.
- **Focus**: tap to focus and meter. Press and hold to lock focus and exposure.
- **Shutter**: the on-screen button, the Camera Control or a volume button. **Flash**: the bolt at the top left.
- **After the shot**, tap the thumbnail:
  - The sliders are the recipe's: NOSH's Recipe has Exposure, Grain and Grain size, and another recipe brings its
    own. Pinch or double-tap to see the grain at 100%.
  - Save replaces the photo in Photos as an edit, which Photos can revert.
  - Share sends the RAW (DNG) or the JPEG.
  - Delete offers Delete RAW (the photo stays, as its JPEG) or Delete RAW + JPEG (from Photos too; iOS asks first).
- **Location**: photos carry where they were taken when Location Services allow it for Clicky (iOS asks once;
  Settings › Privacy & Security › Location Services › Clicky).
  - Without Precise Location, iOS gives only an approximate place. With Never, photos aren't tagged.
  - The location goes into the RAW, the JPEG and Photos. The JPEG also carries the camera's details from the RAW
    (lens, exposure, ISO, time).
- **Storage**: each RAW is about 60 MB at 48 MP.
  - RAWs are kept for 7 days, then deleted, and the photo stays in Clicky as its JPEG.
  - The grain sliders still work on the JPEG, slightly less cleanly. Look sliders, like Exposure, need the RAW.
  - Free up space, under the thumbnails in the review screen, deletes all RAWs at once.
  - The RAWs are in Clicky's folder in the Files app, and in Finder while the iPhone is connected.

## How it works

### The engine, the recipe and the app

The **engine** does the heavy lifting: the RAW decode, the pipeline, the blurs and the grain's noise. The **recipe**
supplies the look, grain included. The **app** does the camera work and keeps the photos.

When a recipe is picked or imported, the engine compiles three parts into one GPU program, without fast math:
`Engine/Shaders/Prelude.metal`, then the recipe, then `Engine/Shaders/Pipeline.metal`. It uses that program for the
viewfinder and for every photo taken with the recipe. Recipes are stored by a hash of their content, so a photo is
always redeveloped with exactly the recipe it was taken with.

### Developing a photo

1. **Decode.** Apple's Core Image decodes the ProRAW linearly: no tone curve, local tone mapping, sharpening or noise
   reduction.
2. **Exposure and white balance.** The engine applies them.
3. **The recipe.** Tone and colour per pixel. Then local contrast and glow, through Gaussian blurs identical to
   OpenCV's, so a recipe can be checked against a Python reference. Then the recipe's grain, made from noise fields
   the engine draws at the recipe's sizes.
4. **The JPEG.** Clicky's own writer encodes quality 95, 4:4:4, with an sRGB profile, spreading the rows of blocks
   across the CPU cores.

Everything after the decode runs in Metal compute kernels:

- The blurs use a tiled kernel that reads each row from on-chip memory once, with the second pass on a transposed
  copy.
- 48 MP photos develop in horizontal bands sized from the memory iOS allows. The bands overlap enough that the result
  equals a whole-frame develop.
- Clicky asks iOS for its increased memory limit (6.4 GB instead of 3.5 GB on iPhone 17 Pro; free Apple IDs get it
  too), so a 48 MP photo develops in 2 bands.

### The camera

All three cameras deliver 48 MP ProRAW only with global tone mapping off. With it on, iOS switches off its multi-frame
merging for photos and delivers 12 MP, in any light (measured on iPhone 17 Pro).

The Center Stage selfie camera works differently from the others:

- Its sensor is square, and it is upright when the phone is upright.
- Its live video arrives turned 90 degrees unless asked otherwise.
- Apple names its portrait framing "4x3", because sizes are given for the phone held sideways.

### The viewfinder

iPhones give apps no live RAW, so the viewfinder works from the camera's processed video, which keeps Apple's local
tone mapping.

- **Calibration.** The viewfinder converts the video back to linear light with a per-camera curve, then runs the
  recipe on it.
- **Learning from every shot.** The grey areas of the frame at the shutter are compared with the RAW, and the curve
  learns from the difference. The curve is the same for red, green and blue, with one constant colour correction per
  camera. Separate curves per channel drifted apart with the scene's colours and drew coloured rings.
- **Info button.** It shows how far off the last shot was.
- **Pausing.** While a photo develops, the viewfinder holds its last frame and the top bar shows a spinner, so the
  GPU works on the photo alone.
- **Heat.** The viewfinder is the app's steady load. It draws only when the camera delivers a new frame. When iOS
  reports the phone as hot, it draws fewer frames at a smaller size: every 2nd frame at 3/4 size at "serious", every
  3rd at half size at "critical".

### Grain after the RAW is gone

The grain is known exactly: the photo's seed and its slider values recreate it. So Clicky subtracts the grain from the
JPEG that the RAW made, and adds the new grain.

- With the same settings, this gives back the original within half a level.
- With other settings, the result lands within about 2 levels of a develop from the RAW, most of that the JPEG's own
  compression.
- It always starts from the first JPEG, so edits don't compound.

## Project layout

```
Package.swift            the engine as a Swift package (ClickyEngine) and the Mac tool (clicky)
Engine/                  the engine: no look of its own, and it knows nothing of the app
  RawDecoder.swift         Apple's linear ProRAW decode, white balance and exposure
  Recipe.swift             a recipe: source, name, content hash, settings and sliders
  LookEngine*.swift        the pipeline: develop (in bands), grain, live preview
  GaussMath.swift          Gaussian kernels, identical to OpenCV's
  JPEGEncoder.swift        the parallel JPEG writer
  PhotoMetadata.swift      EXIF, GPS and orientation for the JPEG
  Shaders/                 the GPU code, compiled together with each recipe
Recipes/NOSH's.metal     the built-in recipe
Examples/Mono.metal      the smallest complete recipe
App/                     the iPhone app (SwiftUI), linking the engine
  Camera/                  capture session, focal lengths, selfie camera (Center Stage), capture, location
  Viewfinder/              the live view through the recipe, and its calibration from every shot
  Photos/                  the shots kept in Clicky, developing and saving them, the photo library
  Screens/                 the camera, review and recipe screens
  AppModel.swift           wires these together
  RecipeBook.swift         the built-in and imported recipes
Config/                  build settings, Info.plist, entitlements; Signing.xcconfig is yours (not in git)
Tools/clicky/            the Mac tool
Tools/make_icon.py       draws the app icon (Python with numpy, opencv-python and Pillow)
RECIPES.md               how to write a recipe
```

## The Mac tool

`swift build -c release` builds `clicky`. It develops photos with a recipe exactly as the app does, using the same
engine. Without `--recipe`, it uses NOSH's Recipe.

```
.build/release/clicky check YourRecipe.metal                            # compile it; print its settings or errors
.build/release/clicky render IN.dng OUT.jpg --recipe YourRecipe.metal   # develop a DNG
.build/release/clicky render IN.dng OUT.jpg --set exposure=0.5,grain=150   # with slider values
.build/release/clicky render IN.dng OUT.jpg --crop 2.0833               # the 50 mm path: centre crop, then develop
.build/release/clicky regrain IN.jpg OUT.png --set grain=150            # new grain on a JPEG whose RAW is gone
.build/release/clicky preview FRAME.png OUT.png                         # the viewfinder's pipeline on a video frame
.build/release/clicky decode IN.dng OUT.f32 --scale 4                   # Apple's linear decode alone
.build/release/clicky linear IN.f32 OUT.png                             # the recipe on a scene-linear image
```

More options:

- Output can be `.jpg`, `.png` or `.f32` (a `W H` line, then float32 RGB).
- `--no-grain` leaves the grain out.
- `--bands N` develops in bands of N rows, which gives the same pixels.
- `--seed N` sets the grain's seed.
- `--ev E` sets the exposure.

The comment at the top of `Tools/clicky/main.swift` lists them all.

## Limits

- **The viewfinder can differ from the photo.** It works from processed video, so the difference shows mostly in
  high-contrast scenes and in highlights that clip in the video but not in the RAW. Apple Log can't be used while
  taking photos.
- **ProRAW only.** Apple's decoder isn't linear for Bayer DNGs.
- **Developing needs the app on screen.** iOS gives apps the GPU only while they're on screen, and Background GPU
  Access isn't open to free Apple IDs. If you leave Clicky right after taking a photo, the photo still arrives and
  its RAW is saved. It develops when you come back, or at the next launch if iOS ended the app meanwhile.
- **The phone warms up with long use.** The live viewfinder runs the recipe on every frame, and a warm phone develops
  more slowly (7–9 s instead of 3–5 s for 48 MP on iPhone 17 Pro).

## License

Clicky is released under the [MIT License](LICENSE). Recipes you write are yours: share them under any terms you like.
