import CoreImage
import Foundation
import Metal
import MetalPerformanceShaders
import simd

/// The GPU and Core Image context every recipe's engine shares.
public final class GPU {
    public let device: MTLDevice
    public let queue: MTLCommandQueue
    public let ciContext: CIContext

    public init(device: MTLDevice? = nil) throws {
        guard let dev = device ?? MTLCreateSystemDefaultDevice(), let q = dev.makeCommandQueue() else {
            throw LookEngineError.noMetalDevice
        }
        self.device = dev
        queue = q
        let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        ciContext = CIContext(mtlCommandQueue: q, options: [.workingColorSpace: linear, .workingFormat: CIFormat.RGBAf,
                                                            .cacheIntermediates: false, .name: "Clicky"])
    }
}

/// A recipe compiled into the pipeline: everything that develops (LookEngine+Develop), grains (+Grain) and shows
/// (+Preview) photos with that recipe. The engine has no look of its own: the look, grain included, is the recipe's.
public final class LookEngine {
    public let recipe: Recipe
    public let settings: RecipeSettings
    /// The recipe's sliders: the review screen's adjustments, read by its functions.
    public let sliders: [RecipeSlider]
    public let gpu: GPU
    public var device: MTLDevice { gpu.device }
    public var queue: MTLCommandQueue { gpu.queue }
    public var ciContext: CIContext { gpu.ciContext }

    /// The RAW's exposure convention every recipe receives: linear RAW x 2^(BaselineExposure + 2 + ev).
    public static let rawHeadroomEV = 2.0
    /// Testing: develop and grain in bands of this many rows (nil: from the memory budget).
    public var forcedBandRows: Int?
    /// Called with a short description of each develop (diagnostics).
    public var log: ((String) -> Void)?
    /// GPU milliseconds per stage label, summed since the last `resetTimings()` (diagnostics).
    public internal(set) var timings = [String: Double]()
    public func resetTimings() { timings.removeAll() }

    var pipelines = [String: MTLComputePipelineState]()
    let cacheLock = NSLock()                                // the two caches below
    var kernelCache = [Double: (MTLBuffer, Int32)]()        // Gaussian weights by sigma
    var sizeCache = [[Float]: [Float]]()                     // grain field sizes by slider values
    var mpsCache = [Int: MPSImageGaussianBlur]()             // the viewfinder's blurs (its thread only)
    lazy var mpsSupported = MPSSupportsMTLDevice(device)
    var dummy: MTLTexture!                                   // binds the grain's unused field slots
    /// A GPU step that failed in the develop under way (iOS refuses GPU work from an app in the background): the
    /// result would be incomplete, so the develop throws instead (checkGPU).
    var gpuError: Error?

    static let kernelNames = ["recipe_settings", "recipe_grain_sizes", "color_linear", "color_camera", "blur_rows1",
                              "blur_rows4", "detail", "finish", "encoded_maps", "store_rows", "copy_band", "band_sq",
                              "grain_maps", "noise_fill", "grain_apply", "copy_rgb", "present"]

    /// Compiles the recipe with the pipeline (Shaders/Prelude.metal + the recipe + Shaders/Pipeline.metal), without
    /// fast math, and reads its settings and sliders. Errors are the compiler's, with line numbers in the recipe.
    public init(recipe: Recipe, gpu: GPU) throws {
        self.recipe = recipe
        self.gpu = gpu
        let source = try Self.shader("Prelude") + "\n#line 1 \"\(recipe.name)\"\n" + recipe.source
            + "\n#line 1 \"Pipeline.metal\"\n" + Self.shader("Pipeline")
        let opts = MTLCompileOptions()
        opts.mathMode = .safe
        let lib: MTLLibrary
        do { lib = try gpu.device.makeLibrary(source: source, options: opts) } catch {
            throw LookEngineError.recipe(Self.compilerMessage(error))
        }
        for name in Self.kernelNames {
            guard let fn = lib.makeFunction(name: name) else { throw LookEngineError.missingKernel(name) }
            pipelines[name] = try gpu.device.makeComputePipelineState(function: fn)
        }
        settings = RecipeSettings(Self.readFloats(pipelines["recipe_settings"]!, gpu, count: RecipeSettings.count))
        sliders = try RecipeSlider.parse(recipe.source)
        guard sliders.count == settings.sliderCount else {
            throw LookEngineError.recipe("Clicky reads \(sliders.count) SLIDER lines but the compiler sees \(settings.sliderCount): "
                                         + "write each on a line of its own, outside comments and #if (RECIPES.md)")
        }
        dummy = texture(1, 1, .r32Float)
    }

    /// The engine's half of every recipe's program: Shaders/, a resource of this package.
    static func shader(_ name: String) throws -> String {
        guard let url = Bundle.module.url(forResource: name, withExtension: "metal", subdirectory: "Shaders") else {
            throw LookEngineError.missingResource("Shaders/\(name).metal")
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// The compiler's errors, without its warnings and notes.
    static func compilerMessage(_ error: Error) -> String {
        let text = (error as NSError).localizedDescription
        let errors = text.split(separator: "\n").filter { $0.contains("error:") }
        return errors.isEmpty ? text : errors.prefix(4).joined(separator: "\n")
    }

    /// Runs a one-thread kernel that writes `count` floats to buffer 0 (given the sliders at buffer 1), and reads them.
    static func readFloats(_ p: MTLComputePipelineState, _ gpu: GPU, count: Int, sliders: [Float]? = nil) -> [Float] {
        let buf = gpu.device.makeBuffer(length: max(count, 1) * 4, options: .storageModeShared)!
        let cmd = gpu.queue.makeCommandBuffer()!, e = cmd.makeComputeCommandEncoder()!
        e.setComputePipelineState(p)
        e.setBuffer(buf, offset: 0, index: 0)
        if let sliders { sliders.withUnsafeBytes { e.setBytes($0.baseAddress!, length: $0.count, index: 1) } }
        e.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
        e.endEncoding(); cmd.commit(); cmd.waitUntilCompleted()
        return Array(UnsafeBufferPointer(start: buf.contents().assumingMemoryBound(to: Float.self), count: count))
    }

    // ------------------------------------------------------------ sliders
    /// Each slider at its default.
    public var defaults: SliderValues { Dictionary(uniqueKeysWithValues: sliders.map { ($0.name, $0.defaultValue) }) }

    /// What the recipe's functions read as s[name]: the values by name (missing ones at their default), in range.
    public func sliderVector(_ values: SliderValues) -> [Float] {
        var v = sliders.map { Float(min($0.max, max($0.min, values[$0.name] ?? $0.defaultValue))) }
        v += [Float](repeating: 0, count: RecipeSlider.limit - v.count)
        return v
    }

    /// The same look: equal values for every slider but the grain ones (a develop can be reused for new grain).
    public func sameLook(_ a: [Float], _ b: [Float]) -> Bool {
        zip(sliders.indices, sliders).allSatisfy { i, s in s.grainOnly || a[i] == b[i] }
    }

    /// Binds a sliderVector for the recipe's functions (struct Sliders in Prelude.metal).
    func setSliders(_ e: MTLComputeCommandEncoder, _ v: [Float], index: Int) {
        v.withUnsafeBytes { e.setBytes($0.baseAddress!, length: $0.count, index: index) }
    }

    // ------------------------------------------------------------ GPU helpers
    func texture(_ w: Int, _ h: Int, _ fmt: MTLPixelFormat, shared: Bool = false, renderTarget: Bool = false) -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: fmt, width: w, height: h, mipmapped: false)
        d.usage = renderTarget ? [.shaderRead, .shaderWrite, .renderTarget] : [.shaderRead, .shaderWrite]
        d.storageMode = shared ? .shared : .private
        return device.makeTexture(descriptor: d)!
    }

    func dispatch(_ enc: MTLComputeCommandEncoder, _ name: String, _ w: Int, _ h: Int) {
        let p = pipelines[name]!
        enc.setComputePipelineState(p)
        let tw = p.threadExecutionWidth
        let th = max(1, p.maxTotalThreadsPerThreadgroup / tw)
        enc.dispatchThreads(MTLSize(width: w, height: h, depth: 1), threadsPerThreadgroup: MTLSize(width: tw, height: min(th, 16), depth: 1))
    }

    /// Runs GPU work in a command buffer of its own and waits for it; a failure is kept for checkGPU.
    func run(_ label: String, _ body: (MTLComputeCommandEncoder) -> Void) {
        let cmd = queue.makeCommandBuffer()!
        cmd.label = label
        let enc = cmd.makeComputeCommandEncoder()!
        body(enc)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        if let e = cmd.error {
            NSLog("LookEngine %@: %@", label, String(describing: e))
            if gpuError == nil { gpuError = e }
        }
        timings[label, default: 0] += (cmd.gpuEndTime - cmd.gpuStartTime) * 1000
    }

    /// Throws (and clears) the error of a GPU step that failed since the last check.
    func checkGPU() throws {
        guard let e = gpuError else { return }
        gpuError = nil
        throw LookEngineError.gpu(String(describing: e))
    }

    func gaussian(_ sigma: Double) -> (MTLBuffer, Int32) {
        cacheLock.lock(); defer { cacheLock.unlock() }
        let key = (sigma * 1e6).rounded() / 1e6
        if let k = kernelCache[key] { return k }
        let k = GaussMath.kernel(sigma: sigma).map(Float.init)
        let entry = (device.makeBuffer(bytes: k, length: k.count * 4, options: .storageModeShared)!, Int32(k.count / 2))
        if kernelCache.count > 256 { kernelCache.removeAll() }
        kernelCache[key] = entry
        return entry
    }

    static func radius(_ sigma: Double) -> Int { sigma > 0 ? GaussMath.kernel(sigma: sigma).count / 2 : 0 }

    /// cv2.GaussianBlur(src, (0, 0), sigma) with reflect-101 borders. `tmpT` is a scratch texture of the transposed
    /// size (src.height x src.width) and the destination's channel count: the tiled row kernel runs twice, each pass
    /// writing transposed, so both passes read rows from on-chip threadgroup memory.
    func blur(_ enc: MTLComputeCommandEncoder, _ src: MTLTexture, _ dst: MTLTexture, _ tmpT: MTLTexture, sigma: Double) {
        guard sigma > 0 else { copy(enc, src, dst); return }     // a recipe's 0: no blur
        let (wbuf, r) = gaussian(sigma)
        let scalar = Self.channels(dst.pixelFormat) == 1
        let bytes = (256 + 2 * Int(r)) * (scalar ? 4 : 8)
        precondition(bytes <= device.maxThreadgroupMemoryLength && tmpT.width == src.height && tmpT.height == src.width,
                     "blur: radius \(r) too wide for threadgroup memory, or the scratch texture isn't transposed")
        for (from, to) in [(src, tmpT), (tmpT, dst)] {
            var rr = r
            enc.setComputePipelineState(pipelines[scalar ? "blur_rows1" : "blur_rows4"]!)
            enc.setTexture(from, index: 0); enc.setTexture(to, index: 1)
            enc.setBuffer(wbuf, offset: 0, index: 0)
            enc.setBytes(&rr, length: 4, index: 1)
            enc.setThreadgroupMemoryLength((bytes + 15) / 16 * 16, index: 0)
            enc.dispatchThreadgroups(MTLSize(width: (from.width + 255) / 256, height: from.height, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        }
    }

    func copy(_ enc: MTLComputeCommandEncoder, _ src: MTLTexture, _ dst: MTLTexture) {
        var zero: Int32 = 0
        enc.setTexture(src, index: 0); enc.setTexture(dst, index: 1)
        enc.setBytes(&zero, length: 4, index: 0)
        dispatch(enc, "copy_band", dst.width, dst.height)
    }

    static func channels(_ f: MTLPixelFormat) -> Int {
        switch f {
        case .r8Unorm, .r16Float, .r32Float: return 1
        case .rg16Float, .rg32Float: return 2
        default: return 4
        }
    }

    // ------------------------------------------------------------ read-back and upload
    public func makeOutputTexture(width: Int, height: Int, float: Bool = false) -> MTLTexture {
        texture(width, height, float ? .rgba32Float : .rgba8Unorm, shared: true)
    }

    func rgba8(_ t: MTLTexture) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: t.width * t.height * 4)
        t.getBytes(&out, bytesPerRow: t.width * 4, from: MTLRegionMake2D(0, 0, t.width, t.height), mipmapLevel: 0)
        return out
    }

    public func rgbaFloat(_ t: MTLTexture) -> [Float] {
        var out = [Float](repeating: 0, count: t.width * t.height * 4)
        t.getBytes(&out, bytesPerRow: t.width * 16, from: MTLRegionMake2D(0, 0, t.width, t.height), mipmapLevel: 0)
        return out
    }

    /// Uploads a scene-linear RGB float image (rows top to bottom) as an rgba32Float texture.
    public func makeLinearTexture(rgb: [Float], width: Int, height: Int) -> MTLTexture {
        var rgba = [Float](repeating: 1, count: width * height * 4)
        for i in 0..<(width * height) { rgba[i * 4] = rgb[i * 3]; rgba[i * 4 + 1] = rgb[i * 3 + 1]; rgba[i * 4 + 2] = rgb[i * 3 + 2] }
        let t = texture(width, height, .rgba32Float, shared: true)
        t.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: rgba, bytesPerRow: width * 16)
        return t
    }
}

// GPU-side struct (layout matches Shaders/Pipeline.metal): the input's white balance and exposure.
struct InputUniforms {
    var m0: SIMD4<Float>, m1: SIMD4<Float>, m2: SIMD4<Float>
    var scale: Float
    var pad0: Float = 0, pad1: Float = 0, pad2: Float = 0

    init(matrix M: simd_double3x3, scale: Double) {
        func row(_ i: Int) -> SIMD4<Float> { SIMD4(Float(M[0][i]), Float(M[1][i]), Float(M[2][i]), 0) }
        m0 = row(0); m1 = row(1); m2 = row(2)
        self.scale = Float(scale)
    }
}

public enum LookEngineError: Error, CustomStringConvertible {
    case noMetalDevice
    case missingResource(String)
    case missingKernel(String)
    case recipe(String)
    case decodeFailed(String)
    case gpu(String)                // a GPU step failed (in the background, iOS refuses GPU work)

    public var description: String {
        switch self {
        case .noMetalDevice: return "No Metal device"
        case .missingResource(let s): return "Missing resource \(s)"
        case .missingKernel(let s): return "Missing Metal kernel \(s)"
        case .recipe(let s): return s
        case .decodeFailed(let s): return "RAW decode failed: \(s)"
        case .gpu(let s): return "GPU work stopped: \(s)"
        }
    }
}
