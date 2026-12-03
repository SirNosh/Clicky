import CoreImage
import Foundation
import Metal
import simd
#if os(iOS)
import os
#endif

/// A developed photo up to the grain (the recipe's output and the grain maps), kept on the GPU so the grain can be
/// redone quickly with other grain sliders. Full precision up to 16 MP; half precision above (48 MP).
public final class DevelopedImage {
    public let width: Int
    public let height: Int
    public let sliders: [Float]     // the slider values it was developed with (LookEngine.sliderVector)
    let seed: UInt64
    let compact: Bool
    let enc: MTLTexture             // the recipe's output, encoded sRGB
    let maps: MTLTexture            // the grain maps: local detail, smoothed mask
    init(width: Int, height: Int, seed: UInt64, compact: Bool, sliders: [Float], enc: MTLTexture, maps: MTLTexture) {
        self.width = width; self.height = height; self.seed = seed; self.compact = compact; self.sliders = sliders
        self.enc = enc; self.maps = maps
    }
}

extension LookEngine {
    /// Images above this many pixels develop in half precision (memory); below, everything is float32 (exact).
    static let compactPixels = 16_000_000

    /// Decodes a DNG and develops it with the recipe and these slider values, up to the grain (and the grain maps).
    /// crop > 1: only the centre 1/crop of the frame (35 and 50 mm from the main camera), developed as a photo of its
    /// own, so the recipe's sizes (local contrast, glow, grain) follow the cropped photo's width. maxSide: decode
    /// smaller (a quick look while a slider moves; every size in a recipe follows the photo's width, so it looks alike).
    public func developRAW(url: URL, ev: Double, seed: UInt64, crop: Double = 1, values: SliderValues = [:],
                           maxSide: Int? = nil) throws -> (DevelopedImage, RawInfo) {
        var (filter, info) = try RawDecoder.linearFilter(url: url)
        if let m = maxSide, max(info.width, info.height) > m {
            filter.scaleFactor = Float(Double(m) / Double(max(info.width, info.height)))
        }
        guard var image = filter.outputImage else { throw LookEngineError.decodeFailed("no output image") }
        image = image.transformed(by: CGAffineTransform(translationX: -image.extent.origin.x, y: -image.extent.origin.y))
        info.width = Int(image.extent.width.rounded()); info.height = Int(image.extent.height.rounded())
        if crop > 1 {
            let w = (Double(info.width) / crop).rounded(), h = (Double(info.height) / crop).rounded()
            let x0 = ((Double(info.width) - w) / 2).rounded(), y0 = ((Double(info.height) - h) / 2).rounded()
            image = image.cropped(to: CGRect(x: x0, y: y0, width: w, height: h))
                .transformed(by: CGAffineTransform(translationX: -x0, y: -y0))
            info.width = Int(w); info.height = Int(h)
        }
        let W = info.width, H = info.height
        let (M, scale) = info.inputTransform(ev: ev, ambience: settings.ambience, headroomEV: Self.rawHeadroomEV)
        let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
        let d = try developBands(width: W, height: H, uniforms: InputUniforms(matrix: M, scale: scale), sliders: sliderVector(values),
                                 seed: seed, decodeBytes: W * H * 16) { strip, top in
            // rows [top, top + strip.height) of the photo (rows counted from the top; Core Image counts from the bottom)
            let dest = CIRenderDestination(mtlTexture: strip, commandBuffer: nil)
            dest.colorSpace = linear
            dest.isFlipped = true
            dest.alphaMode = .none
            let rect = CGRect(x: 0, y: H - top - strip.height, width: W, height: strip.height)
            let t0 = Date()
            try self.ciContext.startTask(toRender: image, from: rect, to: dest, at: .zero).waitUntilCompleted()
            self.timings["decode (Core Image)", default: 0] += Date().timeIntervalSince(t0) * 1000
        }
        try checkGPU()
        return (d, info)
    }

    /// A finished JPEG as the base for new grain, for a photo whose RAW is gone. Its grain is known exactly (the shot's
    /// seed and the slider values it was made with give the same grain again), so it is subtracted, not smoothed away;
    /// the grain maps are measured from the JPEG. What's left of the old grain is the JPEG's own rounding, about a level.
    public func developJPEG(url: URL, seed: UInt64, made: SliderValues) throws -> DevelopedImage {
        guard let jpeg = CIImage(contentsOf: url) else { throw LookEngineError.decodeFailed("can't read \(url.lastPathComponent)") }
        let W = Int(jpeg.extent.width), H = Int(jpeg.extent.height)
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)
        let v = sliderVector(made)
        let grained = try developBands(width: W, height: H, uniforms: nil, sliders: v, seed: seed, decodeBytes: W * H * 8) { strip, top in
            let dest = CIRenderDestination(mtlTexture: strip, commandBuffer: nil)
            dest.colorSpace = srgb                      // encoded values, as a recipe writes them
            dest.isFlipped = true
            dest.alphaMode = .none
            let rect = CGRect(x: 0, y: H - top - strip.height, width: W, height: strip.height)
            try self.ciContext.startTask(toRender: jpeg, from: rect, to: dest, at: .zero).waitUntilCompleted()
        }
        // Take the grain out twice: its strength follows each pixel's tone, so the second time use the tones of the
        // first result, which are close to the clean ones it was made on. Adding the same grain back then gives the
        // JPEG again.
        try checkGPU()
        let format: MTLPixelFormat = grained.compact ? .rgba16Float : .rgba32Float
        let first = texture(W, H, format), base = texture(W, H, format)
        try applyGrain(grained, made, into: first, sign: -1)
        try applyGrain(DevelopedImage(width: W, height: H, seed: seed, compact: grained.compact, sliders: v, enc: first, maps: grained.maps),
                       made, into: base, onto: grained.enc, sign: -1)
        return DevelopedImage(width: W, height: H, seed: seed, compact: grained.compact, sliders: v, enc: base, maps: grained.maps)
    }

    /// Develops a scene-linear image (sRGB primaries, exposure and white balance applied) with the recipe: the engine
    /// alone, without the RAW decode, to check it against a reference.
    public func develop(linear input: MTLTexture, seed: UInt64, values: SliderValues = [:]) -> DevelopedImage {
        try! developBands(width: input.width, height: input.height, uniforms: InputUniforms(matrix: matrix_identity_double3x3, scale: 1),
                          sliders: sliderVector(values), seed: seed) { strip, top in
            var offset = Int32(top)
            self.run("band input") { e in
                e.setTexture(input, index: 0); e.setTexture(strip, index: 1)
                e.setBytes(&offset, length: 4, index: 0)
                self.dispatch(e, "copy_band", strip.width, strip.height)
            }
        }
    }

    /// The develop in horizontal bands that fit the memory budget, each with enough rows of context above and below
    /// (developApron) that the result equals a whole-frame develop. `fill` writes the input's rows [top, top + h) into
    /// a band's texture. uniforms nil: the input is already encoded (a JPEG), only the grain maps are made.
    /// decodeBytes: what Core Image may hold while it decodes the input for the bands.
    func developBands(width W: Int, height H: Int, uniforms: InputUniforms?, sliders: [Float], seed: UInt64,
                      decodeBytes: Int = 0, fill: (MTLTexture, Int) throws -> Void) throws -> DevelopedImage {
        let compact = W * H > Self.compactPixels
        let kept = W * H * (compact ? 12 : 24)
        waitForMemory(kept + decodeBytes + 400_000_000)
        let d = DevelopedImage(width: W, height: H, seed: seed, compact: compact, sliders: sliders,
                               enc: texture(W, H, compact ? .rgba16Float : .rgba32Float),
                               maps: texture(W, H, compact ? .rg16Float : .rg32Float))
        let apron = developApron(width: W)
        let band = bandRows(width: W, height: H, apron: apron, bytesPerPixel: compact ? 48 : 64,
                            budget: max(memoryBudget(reserve: decodeBytes) - kept, 200_000_000))
        log?("develop \(W)x\(H)\(compact ? " (half precision)" : ""): \(Int((Double(H) / Double(band)).rounded(.up))) band(s) of \(band) rows, overlap \(apron)\(freeMemoryText)")
        var y0 = 0
        while y0 < H {
            let y1 = min(H, y0 + band), a0 = max(0, y0 - apron), a1 = min(H, y1 + apron)
            try autoreleasepool {
                let input = texture(W, a1 - a0, compact ? .rgba16Float : .rgba32Float, renderTarget: true)
                try fill(input, a0)
                developBand(input, fullWidth: W, compact: compact, uniforms: uniforms, sliders: sliders, into: d,
                            bandRow: y0 - a0, rows: y1 - y0, globalRow: y0)
            }
            y0 = y1
        }
        return d
    }

    /// The recipe (nothing for an encoded input) and the grain maps on one band; its rows [bandRow, bandRow + rows)
    /// are exact and stored at globalRow.
    private func developBand(_ input: MTLTexture, fullWidth W: Int, compact: Bool, uniforms: InputUniforms?, sliders S: [Float],
                             into d: DevelopedImage, bandRow: Int, rows: Int, globalRow: Int) {
        let w = input.width, h = input.height
        let s = Double(W) / 4000
        let enc: MTLTexture, ytex: MTLTexture, mask0: MTLTexture
        if var U = uniforms {
            // 1. tone and colour, per pixel
            var work: MTLTexture? = texture(w, h, .rgba32Float), detail: MTLTexture? = texture(w, h, .r32Float)
            run("color") { e in
                e.setTextures([input, work, detail], range: 0..<3)
                e.setBytes(&U, length: MemoryLayout<InputUniforms>.stride, index: 0)
                setSliders(e, S, index: 1)
                dispatch(e, "color_linear", w, h)
            }
            // 2. local contrast (two blurs of the detail channel), back to RGB; the glow source
            let rgb = texture(w, h, compact ? .rgba16Float : .rgba32Float), glowSrc = texture(w, h, .rgba16Float)
            do {
                let t1 = texture(h, w, .r32Float), small = texture(w, h, .r32Float), large = texture(w, h, .r32Float)
                run("detail") { e in
                    blur(e, detail!, small, t1, sigma: settings.detailSmall * s)
                    blur(e, detail!, large, t1, sigma: settings.detailLarge * s)
                    e.setTextures([work, small, large, rgb, glowSrc], range: 0..<5)
                    setSliders(e, S, index: 0)
                    dispatch(e, "detail", w, h)
                }
            }
            work = nil; detail = nil
            // 3. glow and the output pixel; luma and mask for the grain maps
            enc = texture(w, h, compact ? .rgba16Float : .rgba32Float)
            ytex = texture(w, h, .r32Float); mask0 = texture(w, h, .r32Float)
            let gt = texture(h, w, .rgba16Float), glow = texture(w, h, .rgba16Float)
            run("glow") { e in
                blur(e, glowSrc, glow, gt, sigma: settings.glow * Double(W))
                e.setTextures([rgb, glow, enc, ytex, mask0], range: 0..<5)
                setSliders(e, S, index: 0)
                dispatch(e, "finish", w, h)
            }
        } else {
            enc = input
            ytex = texture(w, h, .r32Float); mask0 = texture(w, h, .r32Float)
            run("maps") { e in
                e.setTextures([input, ytex, mask0], range: 0..<3)
                setSliders(e, S, index: 0)
                dispatch(e, "encoded_maps", w, h)
            }
        }
        // 4. the grain maps: local detail (the luma's band-pass, squared and smoothed) and the smoothed mask
        let maps = texture(w, h, compact ? .rg16Float : .rg32Float)
        do {
            let g = settings.grainDetail, t = texture(h, w, .r32Float)
            var hasDetail: Int32 = settings.hasGrainDetail ? 1 : 0
            let ed2 = hasDetail == 1 ? texture(w, h, .r32Float) : ytex
            let emask = settings.grainMaskBlur > 0 ? texture(w, h, .r32Float) : mask0
            run("maps") { e in
                if hasDetail == 1 {
                    let b1 = texture(w, h, .r32Float), b2 = texture(w, h, .r32Float), d2 = texture(w, h, .r32Float)
                    blur(e, ytex, b1, t, sigma: g[0] * s)
                    blur(e, ytex, b2, t, sigma: g[1] * s)
                    e.setTextures([b1, b2, d2], range: 0..<3)
                    dispatch(e, "band_sq", w, h)
                    blur(e, d2, ed2, t, sigma: g[2] * s)
                }
                if emask !== mask0 { blur(e, mask0, emask, t, sigma: settings.grainMaskBlur * s) }
                e.setTextures([ed2, emask, maps], range: 0..<3)
                e.setBytes(&hasDetail, length: 4, index: 0)
                dispatch(e, "grain_maps", w, h)
            }
        }
        var rowsArg = SIMD2<Int32>(Int32(bandRow), Int32(globalRow))
        run("store") { e in
            e.setTextures([enc, maps, d.enc, d.maps], range: 0..<4)
            e.setBytes(&rowsArg, length: 8, index: 0)
            dispatch(e, "store_rows", w, rows)
        }
    }

    // ------------------------------------------------------------ memory and bands
    /// Bytes the develop's own textures may use at once: at most 2.5 GB, and well within what iOS lets this app have
    /// besides `reserve` (Core Image's decode of the input, which isn't ours to size). An app with iOS's increased
    /// memory limit (about 6.4 GB on iPhone 17 Pro) develops 48 MP in 2 bands.
    func memoryBudget(reserve: Int = 0) -> Int {
        #if os(iOS)
        let avail = Int(os_proc_available_memory())
        return avail > 0 ? min(2_500_000_000, max(0, avail - reserve) * 6 / 10) : 900_000_000
        #else
        return 4_000_000_000
        #endif
    }

    /// Waits up to 2 s for at least `bytes` to be available: memory freed by a develop just before comes back a moment
    /// later (Metal returns it in about a second), and iOS stops an app that goes over its limit.
    func waitForMemory(_ bytes: Int) {
        #if os(iOS)
        let until = Date().addingTimeInterval(2)
        while Int(os_proc_available_memory()) < bytes, Date() < until { Thread.sleep(forTimeInterval: 0.1) }
        #endif
    }

    /// Memory available to the app, for the develop log.
    var freeMemoryText: String {
        #if os(iOS)
        return String(format: ", %.2f GB free", Double(os_proc_available_memory()) / 1e9)
        #else
        return ""
        #endif
    }

    /// Rows per band so that `bytesPerPixel` x width x (band + 2 apron) fits in `budget`.
    func bandRows(width W: Int, height H: Int, apron: Int, bytesPerPixel: Int, budget: Int) -> Int {
        if let f = forcedBandRows { return max(1, min(H, f)) }
        let rows = budget / max(1, W * bytesPerPixel) - 2 * apron
        return rows >= H ? H : max(256, rows)
    }

    /// Rows of context a band needs above and below so every spatial step is exact: the chain of the recipe's local
    /// contrast and glow blurs, then the grain maps (the local detail's band-pass and smoothing, or the mask's).
    func developApron(width W: Int) -> Int {
        let s = Double(W) / 4000
        let look = Self.radius(max(settings.detailSmall, settings.detailLarge) * s) + Self.radius(settings.glow * Double(W))
        let g = settings.grainDetail
        let detail = settings.hasGrainDetail ? Self.radius(max(g[0], g[1]) * s) + Self.radius(g[2] * s) : 0
        return look + max(detail, Self.radius(settings.grainMaskBlur * s))
    }
}
