import CryptoKit
import Foundation
import Metal

// GPU-side structs (layouts match Shaders/Pipeline.metal).
struct NoiseParams { var s0: UInt32; var s1: UInt32; var originX: Int32 = 0; var originY: Int32 }
typealias Float8 = (Float, Float, Float, Float, Float, Float, Float, Float)
struct GrainParams {
    var originY: Int32; var rowStart: Int32; var rowEnd: Int32; var count: Int32
    var sign: Float; var pad0: Float = 0, pad1: Float = 0, pad2: Float = 0
    var coef: Float8
    var rms1px: Float8
}

private func float8(_ a: [Float]) -> Float8 {
    let v = a + [Float](repeating: 0, count: max(0, 8 - a.count))
    return (v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7])
}

/// The grain is the recipe's (recipe_grain_size, recipe_grain); the engine draws its noise fields and puts it on.
extension LookEngine {
    /// The most noise fields a recipe can use (RECIPE_GRAIN_FIELDS).
    static let maxGrainFields = 8

    /// A photo's grain seed: the first 8 bytes of its RAW's SHA-256 (little-endian). The same photo always gets the
    /// same grain, on the iPhone and in the Mac tool, which is also how a JPEG's grain can be taken out again.
    public static func grainSeed(of data: Data) -> UInt64 {
        Array(SHA256.hash(data: data)).prefix(8).enumerated().reduce(UInt64(0)) { $0 | (UInt64($1.element) << (8 * UInt64($1.offset))) }
    }

    /// The finished photo: the developed image with its grain for these slider values, 8-bit RGBA, rows top to bottom.
    public func pixels(_ d: DevelopedImage, _ values: SliderValues, grain: Bool = true) throws -> [UInt8] {
        let out = makeOutputTexture(width: d.width, height: d.height)
        try applyGrain(d, values, into: out, grain: grain)
        return rgba8(out)
    }

    /// The same in float RGBA (0..1), for validation.
    public func floatPixels(_ d: DevelopedImage, _ values: SliderValues, grain: Bool = true) throws -> [Float] {
        let out = makeOutputTexture(width: d.width, height: d.height, float: true)
        try applyGrain(d, values, into: out, grain: grain)
        return rgbaFloat(out)
    }

    /// The grain on the developed image, with these slider values, into `output` (rgba8Unorm, or rgba32Float). sign -1
    /// takes a known grain out (developJPEG); `image`: put the grain on this instead of d.enc, which still sets the
    /// grain. grain false (or a recipe without grain fields): the image as it is.
    func applyGrain(_ d: DevelopedImage, _ values: SliderValues, into output: MTLTexture, onto image: MTLTexture? = nil,
                    sign: Float = 1, grain: Bool = true) throws {
        let W = d.width, H = d.height
        guard grain, settings.grainFields > 0 else {
            run("copy") { e in
                e.setTexture(image ?? d.enc, index: 0); e.setTexture(output, index: 1)
                dispatch(e, "copy_rgb", W, H)
            }
            try checkGPU()
            return
        }
        let S = sliderVector(values)
        let fields = grainFields(S, s: Double(W) / 4000)
        let apron = fields.map { Self.radius($0.sigma) }.max() ?? 0
        let format: MTLPixelFormat = d.compact ? .r16Float : .r32Float
        let kept = W * H * (d.compact ? 16 : 28)
        let band = bandRows(width: W, height: H, apron: apron, bytesPerPixel: (fields.count + 2) * (d.compact ? 2 : 4),
                            budget: max(memoryBudget() - kept, 150_000_000))
        var y0 = 0
        while y0 < H {
            let y1 = min(H, y0 + band), a0 = max(0, y0 - apron), a1 = min(H, y1 + apron), h = a1 - a0
            autoreleasepool {
                let noise = texture(W, h, format), tmp = texture(h, W, format)
                let fieldTextures = fields.map { _ in texture(W, h, format) }
                run("grain") { e in
                    for (i, f) in fields.enumerated() {
                        var np = Self.noiseParams(seed: d.seed, field: i, originY: a0)
                        e.setTexture(noise, index: 0)
                        e.setBytes(&np, length: MemoryLayout<NoiseParams>.stride, index: 0)
                        dispatch(e, "noise_fill", W, h)
                        blur(e, noise, fieldTextures[i], tmp, sigma: f.sigma)
                    }
                    encodeGrainApply(e, enc: d.enc, maps: d.maps, out: output, img: image ?? d.enc, fields: fields,
                                     textures: fieldTextures, sliders: S, originY: a0, rows: (y0 - a0)..<(y1 - a0), sign: sign,
                                     width: W, height: h)
                }
            }
            y0 = y1
        }
        try checkGPU()
    }

    /// The recipe's grain fields for these slider values, drawn for a photo s = W / 4000 times 4000 px wide.
    func grainFields(_ sliders: [Float], s: Double) -> [GaussMath.Field] {
        grainSizes(sliders).map { GaussMath.field(size: Double($0), s: s) }
    }

    /// recipe_grain_size for each field, run on the GPU once per slider values.
    func grainSizes(_ sliders: [Float]) -> [Float] {
        cacheLock.lock()
        if let c = sizeCache[sliders] { cacheLock.unlock(); return c }
        cacheLock.unlock()
        let sizes = Self.readFloats(pipelines["recipe_grain_sizes"]!, gpu, count: settings.grainFields, sliders: sliders)
        cacheLock.lock()
        if sizeCache.count > 64 { sizeCache.removeAll() }
        sizeCache[sliders] = sizes
        cacheLock.unlock()
        return sizes
    }

    /// Field i's white noise. Fields 0 and 1 draw on the photo's seed, then each next pair on seed + 12, + 13, ...:
    /// the numbering Clicky's first grain used, so its photos (whose RAW may be gone) still regrain exactly.
    static func noiseParams(seed: UInt64, field i: Int, originY: Int) -> NoiseParams {
        let base = seed &+ (i < 2 ? 0 : UInt64(11 + i / 2))
        return NoiseParams(s0: UInt32(truncatingIfNeeded: base) ^ (UInt32(i % 2 + 1) &* 0x9E37_79B9),
                           s1: UInt32(truncatingIfNeeded: base >> 32), originY: Int32(originY))
    }

    /// recipe_grain over rows `rows` of a band whose fields are drawn (field textures: the band, from row originY).
    func encodeGrainApply(_ e: MTLComputeCommandEncoder, enc: MTLTexture, maps: MTLTexture, out: MTLTexture,
                          img: MTLTexture, fields: [GaussMath.Field], textures: [MTLTexture], sliders S: [Float],
                          originY: Int, rows: Range<Int>, sign: Float, width: Int, height: Int) {
        var P = GrainParams(originY: Int32(originY), rowStart: Int32(rows.lowerBound), rowEnd: Int32(rows.upperBound),
                            count: Int32(fields.count), sign: sign, coef: float8(fields.map { Float($0.coef) }),
                            rms1px: float8(fields.map { Float($0.rms1px) }))
        e.setTextures([enc, maps, out, img], range: 0..<4)
        for i in 0..<Self.maxGrainFields { e.setTexture(i < textures.count ? textures[i] : dummy, index: 4 + i) }
        e.setBytes(&P, length: MemoryLayout<GrainParams>.stride, index: 0)
        setSliders(e, S, index: 1)
        dispatch(e, "grain_apply", width, height)
    }
}
