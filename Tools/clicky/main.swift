// clicky: Clicky's engine on a Mac. Develops photos with a recipe exactly as the app does: to try a recipe before
// importing it, or to check the engine.
//
//   clicky check R.metal       compiles a recipe and prints its settings and sliders (or the compiler's errors)
//   clicky render IN.dng OUT.(jpg|png|f32) [--recipe R.metal] [--ev E] [--set name=V,...] [--seed N] [--crop K]
//       Apple's RAW decode + the recipe, as the app does after capture (default recipe: Recipes/NOSH's.metal, the
//       app's built-in one). --set: slider values by the recipe's names, the others at their defaults. --crop K: only
//       the centre 1/K of the frame, as for 35 and 50 mm.
//   clicky regrain IN.jpg OUT [--made name=V,...] [--set ...] [--seed N]   new grain on a finished JPEG that was made
//       with the --made slider values (default: the recipe's), as the app does once a photo's RAW is gone
//   clicky linear IN.f32 OUT   the recipe from a scene-linear image (exposure and white balance applied, sRGB
//       primaries): the engine alone, to check it against a reference
//   clicky preview FRAME.png OUT [--curve C.txt]   the viewfinder's pipeline on an 8-bit camera frame. C.txt: 256
//       numbers, camera code value -> scene-linear light at ev 0, or 3 x 256 (R, G, B) (default: the sRGB decode)
//   clicky decode IN.dng OUT.f32 [--scale K]   Apple's linear decode alone, K times smaller
// Everywhere: --no-grain leaves the grain out; --bands N develops and grains in bands of N rows (the same pixels).
// .f32 files: "W H\n" then W*H*3 float32 RGB, rows top to bottom.

import ClickyEngine
import CoreGraphics
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers
import simd

func fail(_ msg: String) -> Never { FileHandle.standardError.write((msg + "\n").data(using: .utf8)!); exit(1) }

var args = Array(CommandLine.arguments.dropFirst())
func flag(_ name: String) -> Bool {
    guard let i = args.firstIndex(of: name) else { return false }
    args.remove(at: i)
    return true
}
func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    let v = args[i + 1]; args.removeSubrange(i...(i + 1)); return v
}
func sliderOption(_ name: String) -> SliderValues {     // "grain=150,grainSize=80"
    guard let v = option(name) else { return [:] }
    return Dictionary(uniqueKeysWithValues: v.split(separator: ",").map { kv in
        let p = kv.split(separator: "=")
        guard p.count == 2, let x = Double(p[1]) else { fail("\(name): write name=value,name=value") }
        return (String(p[0]), x)
    })
}

guard !args.isEmpty else { fail("usage: clicky check|render|regrain|linear|preview|decode ... (see Tools/clicky/main.swift)") }
let cmd = args.removeFirst()
let grain = !flag("--no-grain")
let ev = option("--ev").map { Double($0)! }
let set = sliderOption("--set")
let made = sliderOption("--made")
let seed = option("--seed").map { UInt64($0)! }
let bands = option("--bands").map { Int($0)! }
let crop = option("--crop").map { Double($0)! } ?? 1
let scale = option("--scale").map { Double($0)! } ?? 1
let recipePath = option("--recipe")
let curvePath = option("--curve")
func positional(_ usage: String) -> (String, String) {
    guard args.count == 2 else { fail("usage: clicky \(cmd) \(usage)") }
    return (args[0], args[1])
}

/// The app's built-in recipe, in this repository.
let builtInRecipe = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("Recipes/NOSH's.metal")

func makeEngine(_ path: String? = recipePath) throws -> LookEngine {
    let e = try LookEngine(recipe: Recipe(contentsOf: path.map { URL(fileURLWithPath: $0) } ?? builtInRecipe), gpu: GPU())
    e.forcedBandRows = bands
    e.log = { print("  " + $0) }
    return e
}

func readF32(_ path: String) -> (Int, Int, [Float]) {
    let d = try! Data(contentsOf: URL(fileURLWithPath: path))
    let nl = d.firstIndex(of: 10)!
    let hdr = String(data: d[..<nl], encoding: .utf8)!.split(separator: " ").map { Int($0)! }
    let body = d[(nl + 1)...]
    var f = [Float](repeating: 0, count: hdr[0] * hdr[1] * 3)
    _ = f.withUnsafeMutableBytes { body.copyBytes(to: $0) }
    return (hdr[0], hdr[1], f)
}

func writeF32(_ path: String, _ w: Int, _ h: Int, rgba: [Float]) {
    var rgb = [Float](repeating: 0, count: w * h * 3)
    for i in 0..<(w * h) { rgb[i * 3] = rgba[i * 4]; rgb[i * 3 + 1] = rgba[i * 4 + 1]; rgb[i * 3 + 2] = rgba[i * 4 + 2] }
    var d = "\(w) \(h)\n".data(using: .utf8)!
    rgb.withUnsafeBytes { d.append(contentsOf: $0) }
    try! d.write(to: URL(fileURLWithPath: path))
}

func writePNG(_ path: String, _ w: Int, _ h: Int, rgba8: [UInt8]) {
    let provider = CGDataProvider(data: Data(rgba8) as CFData)!
    let img = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider,
                      decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    let dst = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dst, img, nil)
    CGImageDestinationFinalize(dst)
}

/// The finished photo, with the grain for --set, as .f32, .png or .jpg (the JPEG with the camera's metadata from
/// `source`, as the app writes it).
func output(_ engine: LookEngine, _ dev: DevelopedImage, _ path: String, metadataFrom source: URL? = nil) throws {
    let t0 = Date()
    switch (path as NSString).pathExtension.lowercased() {
    case "f32":
        writeF32(path, dev.width, dev.height, rgba: try engine.floatPixels(dev, set, grain: grain))
    case "png":
        writePNG(path, dev.width, dev.height, rgba8: try engine.pixels(dev, set, grain: grain))
    default:
        let jpeg = JPEGEncoder.encode(rgba: try engine.pixels(dev, set, grain: grain), width: dev.width, height: dev.height)
        try PhotoMetadata.jpeg(jpeg, adding: source.flatMap(PhotoMetadata.metadata)).write(to: URL(fileURLWithPath: path))
    }
    print(String(format: "grain + write %.2f s -> %@", Date().timeIntervalSince(t0), path))
}

do {
    switch cmd {
    case "check":
        guard args.count == 1 else { fail("usage: clicky check RECIPE.metal") }
        do {
            let e = try makeEngine(args[0])
            print("\(e.recipe.name) (id \(e.recipe.id)) compiles. Settings:")
            dump(e.settings)
            print(e.sliders.isEmpty ? "No sliders." : "Sliders:")
            for s in e.sliders {
                print("  \(s.name): \"\(s.label)\" \(s.min)...\(s.max), default \(s.defaultValue) \(s.unit)"
                      + (s.grainOnly ? " (grain)" : " (look)"))
            }
        } catch {
            fail("\(error)")
        }

    case "render":
        let (input, out) = positional("IN.dng OUT.(jpg|png|f32)")
        let engine = try makeEngine()
        let url = URL(fileURLWithPath: input)
        let t0 = Date()
        let (dev, info) = try engine.developRAW(url: url, ev: ev ?? engine.settings.ev,
                                                seed: try seed ?? LookEngine.grainSeed(of: Data(contentsOf: url)),
                                                crop: crop, values: set)
        print(String(format: "develop %dx%d %.2f s  BE %.4f  as-shot multipliers %@", dev.width, dev.height,
                     Date().timeIntervalSince(t0), info.baselineExposure, "\(info.asShotMultipliers)"))
        for (k, v) in engine.timings.sorted(by: { $0.value > $1.value }) { print(String(format: "    %-20@ %7.0f ms", k as NSString, v)) }
        try output(engine, dev, out, metadataFrom: url)

    case "regrain":
        let (input, out) = positional("IN.jpg OUT [--made name=V,...] [--set name=V,...] [--seed N]")
        let engine = try makeEngine()
        try output(engine, try engine.developJPEG(url: URL(fileURLWithPath: input), seed: seed ?? 1, made: made), out)

    case "linear":
        let (input, out) = positional("IN.f32 OUT")
        let engine = try makeEngine()
        let (w, h, rgb) = readF32(input)
        let t0 = Date()
        let dev = engine.develop(linear: engine.makeLinearTexture(rgb: rgb, width: w, height: h), seed: seed ?? 1, values: set)
        print(String(format: "develop %dx%d %.2f s", w, h, Date().timeIntervalSince(t0)))
        try output(engine, dev, out)

    case "preview":
        // the frame as the camera's BGRA texture; the linearisation from --curve
        let (input, out) = positional("FRAME.png OUT.(f32|png) [--ev E] [--curve C.txt]")
        let engine = try makeEngine()
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: input) as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { fail("can't read \(input)") }
        let W = cg.width, H = cg.height
        var bgra = [UInt8](repeating: 0, count: W * H * 4)
        let ctx = CGContext(data: &bgra, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: W, height: H))
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: W, height: H, mipmapped: false)
        desc.usage = .shaderRead
        let cam = engine.device.makeTexture(descriptor: desc)!
        cam.replace(region: MTLRegionMake2D(0, 0, W, H), mipmapLevel: 0, withBytes: bgra, bytesPerRow: W * 4)
        let curve = try curvePath.map { p -> [Float] in
            let v = try String(contentsOfFile: p, encoding: .utf8).split(whereSeparator: \.isWhitespace).compactMap { Float($0) }
            guard v.count == 256 || v.count == 768 else { fail("\(p): write 256 numbers, or 3 x 256") }
            return v
        } ?? (0..<256).map { i in let c = Float(i) / 255; return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        let table = curve.count == 256 ? curve + curve + curve : curve
        let lin = engine.device.makeBuffer(bytes: table, length: table.count * 4, options: .storageModeShared)!
        let targets = engine.makePreviewTargets(width: W, height: H)
        let frame = LookEngine.PreviewFrame(ev: ev ?? engine.settings.ev, ambience: matrix_identity_double3x3,
                                            orientedWidth: W, values: set, grain: grain, seed: seed ?? 1, isP3: false)
        let result = engine.makeOutputTexture(width: W, height: H, float: true)
        var ms = 0.0
        for _ in 0..<2 {                            // the second frame, warm, is timed
            let cmd = engine.queue.makeCommandBuffer()!
            engine.encodePreview(cmd, camera: cam, linearization: lin, targets: targets, frame: frame)
            engine.encodePresent(cmd, source: targets.output, drawable: result, rotation: 0)
            cmd.commit(); cmd.waitUntilCompleted()
            ms = (cmd.gpuEndTime - cmd.gpuStartTime) * 1000
        }
        print(String(format: "viewfinder frame %dx%d: GPU %.1f ms (warm)", W, H, ms))
        let px = engine.rgbaFloat(result)
        if out.hasSuffix(".f32") { writeF32(out, W, H, rgba: px) }
        else { writePNG(out, W, H, rgba8: px.map { UInt8(max(0, min(255, ($0 * 255).rounded()))) }) }

    case "decode":
        // Apple's linear decode alone (linear sRGB, as shot, before the exposure rule), to compare with LibRaw
        let (input, out) = positional("IN.dng OUT.f32 [--scale K]")
        let gpu = try GPU()
        let (f, info) = try RawDecoder.linearFilter(url: URL(fileURLWithPath: input))
        f.scaleFactor = Float(1 / scale)
        guard var img = f.outputImage else { fail("no output image") }
        img = img.transformed(by: CGAffineTransform(translationX: -img.extent.origin.x, y: -img.extent.origin.y))
        let w = Int(img.extent.width), h = Int(img.extent.height)
        var px = [Float](repeating: 0, count: w * h * 4)
        px.withUnsafeMutableBytes { p in
            gpu.ciContext.render(img, toBitmap: p.baseAddress!, rowBytes: w * 16, bounds: CGRect(x: 0, y: 0, width: w, height: h),
                                 format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!)
        }
        writeF32(out, w, h, rgba: px)
        print("decode \(w)x\(h) of \(info.width)x\(info.height) · BE \(info.baselineExposure) · as-shot \(info.asShotMultipliers) · analog balance \(info.analogBalance)")

    default:
        fail("unknown command \(cmd)")
    }
} catch {
    fail("error: \(error)")
}
