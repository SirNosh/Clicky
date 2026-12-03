import Foundation
import Metal
import MetalPerformanceShaders
import simd

// GPU-side structs (layouts match Shaders/Pipeline.metal).
struct CameraUniforms {
    var srcOrigin: SIMD2<Float>
    var srcStep: SIMD2<Float>
    var inScale: Float
    var isP3: Float
    var pad0: Float = 0, pad1: Float = 0
}
struct PresentParams { var rotation: Int32; var mirror: Int32 = 0; var scale: SIMD2<Float>; var offset: SIMD2<Float>; var pad2: SIMD2<Float> = .zero }

/// The live viewfinder: the recipe on each camera frame, with the same kernels as the final render.
extension LookEngine {
    /// Persistent textures for the live preview at one size (any recipe).
    public final class PreviewTargets {
        public let width: Int, height: Int
        let work, detail, rgb, glowSrc, small, large, glow, enc, ytex, mask0, b1, b2, d2, ed2, emask, maps: MTLTexture
        let noise, tmpR, tmpRGBA: MTLTexture
        let fields: [MTLTexture]
        public let output: MTLTexture
        init(_ e: LookEngine, _ w: Int, _ h: Int) {
            width = w; height = h
            work = e.texture(w, h, .rgba32Float); detail = e.texture(w, h, .r16Float)
            rgb = e.texture(w, h, .rgba16Float); glowSrc = e.texture(w, h, .rgba16Float)
            small = e.texture(w, h, .r16Float); large = e.texture(w, h, .r16Float); glow = e.texture(w, h, .rgba16Float)
            enc = e.texture(w, h, .rgba16Float); ytex = e.texture(w, h, .r16Float); mask0 = e.texture(w, h, .r16Float)
            b1 = e.texture(w, h, .r16Float); b2 = e.texture(w, h, .r16Float)
            d2 = e.texture(w, h, .r32Float); ed2 = e.texture(w, h, .r32Float); emask = e.texture(w, h, .r16Float)
            maps = e.texture(w, h, .rg16Float)
            noise = e.texture(w, h, .r16Float)
            fields = (0..<LookEngine.maxGrainFields).map { _ in e.texture(w, h, .r16Float) }
            tmpR = e.texture(h, w, .r32Float); tmpRGBA = e.texture(h, w, .rgba16Float)      // transposed (tiled blur)
            output = e.texture(w, h, .rgba16Float)
        }
    }

    public func makePreviewTargets(width: Int, height: Int) -> PreviewTargets { PreviewTargets(self, width, height) }

    public struct PreviewFrame {
        public var ev: Double                       // the recipe's ev plus the exposure dial
        public var ambience: simd_double3x3         // white-balance ambience matrix for the current white balance
        public var orientedWidth: Int               // the photo's width at preview scale (spatial sizes scale with it)
        public var values: SliderValues             // the sliders (new photos: the defaults)
        public var grain: Bool                      // false: leave the grain out
        public var seed: UInt64
        public var isP3: Bool                       // the frames are Display P3
        public init(ev: Double, ambience: simd_double3x3, orientedWidth: Int, values: SliderValues = [:], grain: Bool = true,
                    seed: UInt64, isP3: Bool) {
            self.ev = ev; self.ambience = ambience; self.orientedWidth = orientedWidth; self.values = values; self.grain = grain
            self.seed = seed; self.isP3 = isP3
        }
    }

    /// Encodes the whole look for one camera frame into `targets.output` (sensor orientation).
    /// `linearization`: 3 x 256 floats, camera code value -> scene-linear light at ev 0 (the app's calibration).
    /// Same kernels as the final render; only the blurs differ: MPS Gaussians where available (borders clamp instead of
    /// reflect, an invisible difference), to fit a 30 fps frame budget.
    public func encodePreview(_ cmd: MTLCommandBuffer, camera: MTLTexture, linearization: MTLBuffer,
                              targets T: PreviewTargets, frame f: PreviewFrame) {
        let W = T.width, H = T.height
        let s = Double(f.orientedWidth) / 4000
        let S = sliderVector(f.values)
        // 1. tone and colour from the camera frame
        compute(cmd) { e in
            var U = InputUniforms(matrix: f.ambience, scale: 1)
            var K = CameraUniforms(srcOrigin: .zero, srcStep: 1 / SIMD2(Float(W), Float(H)), inScale: Float(pow(2, f.ev)),
                                   isP3: f.isP3 ? 1 : 0)
            e.setTextures([camera, T.work, T.detail], range: 0..<3)
            e.setBytes(&U, length: MemoryLayout<InputUniforms>.stride, index: 0)
            e.setBytes(&K, length: MemoryLayout<CameraUniforms>.stride, index: 1)
            e.setBuffer(linearization, offset: 0, index: 2)
            setSliders(e, S, index: 3)
            dispatch(e, "color_camera", W, H)
        }
        // 2. local contrast; the glow source
        vfBlur(cmd, T, T.detail, T.small, settings.detailSmall * s)
        vfBlur(cmd, T, T.detail, T.large, settings.detailLarge * s)
        compute(cmd) { e in
            e.setTextures([T.work, T.small, T.large, T.rgb, T.glowSrc], range: 0..<5)
            setSliders(e, S, index: 0)
            dispatch(e, "detail", W, H)
        }
        // 3. glow and the output pixel
        vfBlur(cmd, T, T.glowSrc, T.glow, settings.glow * Double(f.orientedWidth))
        compute(cmd) { e in
            e.setTextures([T.rgb, T.glow, T.enc, T.ytex, T.mask0], range: 0..<5)
            setSliders(e, S, index: 0)
            dispatch(e, "finish", W, H)
        }
        // 4. the grain maps
        let g = settings.grainDetail
        var hasDetail: Int32 = settings.hasGrainDetail ? 1 : 0
        if hasDetail == 1 {
            vfBlur(cmd, T, T.ytex, T.b1, g[0] * s)
            vfBlur(cmd, T, T.ytex, T.b2, g[1] * s)
            compute(cmd) { e in
                e.setTextures([T.b1, T.b2, T.d2], range: 0..<3)
                dispatch(e, "band_sq", W, H)
            }
            vfBlur(cmd, T, T.d2, T.ed2, g[2] * s)
        }
        vfBlur(cmd, T, T.mask0, T.emask, settings.grainMaskBlur * s)
        compute(cmd) { e in
            e.setTextures([hasDetail == 1 ? T.ed2 : T.ytex, T.emask, T.maps], range: 0..<3)
            e.setBytes(&hasDetail, length: 4, index: 0)
            dispatch(e, "grain_maps", W, H)
        }
        // 5. the grain
        guard f.grain, settings.grainFields > 0 else {
            compute(cmd) { e in
                e.setTexture(T.enc, index: 0); e.setTexture(T.output, index: 1)
                dispatch(e, "copy_rgb", W, H)
            }
            return
        }
        let fields = grainFields(S, s: s)
        for (i, field) in fields.enumerated() {
            compute(cmd) { e in
                var np = Self.noiseParams(seed: f.seed, field: i, originY: 0)
                e.setTexture(T.noise, index: 0)
                e.setBytes(&np, length: MemoryLayout<NoiseParams>.stride, index: 0)
                dispatch(e, "noise_fill", W, H)
            }
            vfBlur(cmd, T, T.noise, T.fields[i], field.sigma)
        }
        compute(cmd) { e in
            encodeGrainApply(e, enc: T.enc, maps: T.maps, out: T.output, img: T.enc, fields: fields,
                             textures: Array(T.fields.prefix(fields.count)), sliders: S, originY: 0, rows: 0..<H, sign: 1,
                             width: W, height: H)
        }
    }

    /// Draws `source` (sensor orientation) upright into `drawable`, rotated by `rotation` degrees clockwise, mirrored
    /// left-right if asked (the selfie camera), and fitted (aspect-fill) to the drawable.
    public func encodePresent(_ cmd: MTLCommandBuffer, source: MTLTexture, drawable: MTLTexture, rotation: Int, mirrored: Bool = false) {
        let rotated = rotation == 90 || rotation == 270
        let iw = Double(rotated ? source.height : source.width), ih = Double(rotated ? source.width : source.height)
        let vw = Double(drawable.width), vh = Double(drawable.height)
        let k = max(vw / iw, vh / ih)                      // aspect fill
        let scale = SIMD2<Float>(Float(iw * k / vw), Float(ih * k / vh))
        var P = PresentParams(rotation: Int32(rotation), mirror: mirrored ? 1 : 0, scale: scale, offset: (SIMD2<Float>(1, 1) - scale) / 2)
        compute(cmd) { e in
            e.label = "present"
            e.setTexture(source, index: 0); e.setTexture(drawable, index: 1)
            e.setBytes(&P, length: MemoryLayout<PresentParams>.stride, index: 0)
            dispatch(e, "present", drawable.width, drawable.height)
        }
    }

    /// Viewfinder blur: MPS where supported, else the exact separable kernels (through a scratch texture).
    private func vfBlur(_ cmd: MTLCommandBuffer, _ T: PreviewTargets, _ src: MTLTexture, _ dst: MTLTexture, _ sigma: Double) {
        if sigma <= 0 {
            compute(cmd) { e in copy(e, src, dst) }
        } else if mpsSupported {
            mps(sigma).encode(commandBuffer: cmd, sourceTexture: src, destinationTexture: dst)
        } else {
            let tmp = dst.pixelFormat == .rgba16Float || dst.pixelFormat == .rgba32Float ? T.tmpRGBA : T.tmpR
            compute(cmd) { e in blur(e, src, dst, tmp, sigma: sigma) }
        }
    }

    private func mps(_ sigma: Double) -> MPSImageGaussianBlur {
        let key = Int((sigma * 1000).rounded())
        if let k = mpsCache[key] { return k }
        let k = MPSImageGaussianBlur(device: device, sigma: Float(sigma))
        k.edgeMode = .clamp
        if mpsCache.count > 64 { mpsCache.removeAll() }
        mpsCache[key] = k
        return k
    }

    private func compute(_ cmd: MTLCommandBuffer, _ body: (MTLComputeCommandEncoder) -> Void) {
        let e = cmd.makeComputeCommandEncoder()!
        body(e)
        e.endEncoding()
    }
}
