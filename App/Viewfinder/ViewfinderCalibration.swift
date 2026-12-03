import ClickyEngine
import CoreImage
import CoreVideo
import Foundation
import Metal
import simd

/// The viewfinder frame at the shutter, reduced to block means of its code values (sensor orientation).
struct FrameSnapshot {
    let width: Int
    let height: Int
    let codes: [SIMD3<Float>]          // mean R, G, B code values 0..255 per block, rows top to bottom
    let rotation: Int                  // the photo's rotation (degrees clockwise) at capture
    let mirrored: Bool                 // the photo is mirrored left-right (a selfie)

    init?(pixelBuffer pb: CVPixelBuffer, rotation: Int, mirrored: Bool, blocksAcross: Int = 64) {
        guard CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_32BGRA else { return nil }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let W = CVPixelBufferGetWidth(pb), H = CVPixelBufferGetHeight(pb), rb = CVPixelBufferGetBytesPerRow(pb)
        let bw = blocksAcross, bh = max(1, Int((Double(H) / Double(W) * Double(bw)).rounded()))
        var codes = [SIMD3<Float>](repeating: .zero, count: bw * bh)
        for by in 0..<bh {
            let y0 = by * H / bh, y1 = max(y0 + 1, (by + 1) * H / bh)
            for bx in 0..<bw {
                let x0 = bx * W / bw, x1 = max(x0 + 1, (bx + 1) * W / bw)
                var s = SIMD3<Float>.zero, n: Float = 0
                var y = y0
                while y < y1 {
                    var x = x0
                    let row = base + y * rb
                    while x < x1 {
                        let p = row + x * 4
                        s += SIMD3(Float(p[2]), Float(p[1]), Float(p[0]))      // BGRA
                        n += 1
                        x += 2
                    }
                    y += 2
                }
                codes[by * bw + bx] = s / max(n, 1)
            }
        }
        self.width = bw; self.height = bh; self.codes = codes; self.rotation = rotation; self.mirrored = mirrored
    }

    /// Block (i, j) of the upright photo grid (width w, height h) -> the snapshot's block, by the capture rotation.
    func upright(_ i: Int, _ j: Int, _ w: Int, _ h: Int) -> SIMD3<Float> {
        let u0 = (Double(i) + 0.5) / Double(w), v = (Double(j) + 0.5) / Double(h)
        let u = mirrored ? 1 - u0 : u0
        let (x, y): (Double, Double)
        switch rotation {
        case 90: (x, y) = (v, 1 - u)
        case 180: (x, y) = (1 - u, 1 - v)
        case 270: (x, y) = (1 - v, u)
        default: (x, y) = (u, v)
        }
        let bx = min(width - 1, Int(x * Double(width))), by = min(height - 1, Int(y * Double(height)))
        return codes[by * width + bx]
    }
}

/// Camera code value -> scene-linear light (the RAW's x at ev 0: Apple decode / largest as-shot multiplier
/// x 2^(BE + 2)), per lens: one 256-entry curve for the brightness, the same for R, G and B, times a constant gain per
/// channel for the colour, the video's white against the RAW's. Constant, so a colour can't change with brightness
/// (rings). Starts from defaultViewfinderCurve (as if the camera's video were rendered with our own base curve) and
/// neutral gains, and learns from every shot: the grey areas of the frame at the shutter are compared with the decoded
/// ProRAW, and the curve and gains move toward what the RAW actually recorded.
final class ViewfinderCalibration {
    /// Per lens (each has its own sensor and video processing): the curve, the gains (EV, mean 0), shots learned,
    /// last error.
    private var curves = [String: [Float]]()
    private var gains = [String: SIMD3<Float>]()
    private var shotCount = [String: Int]()
    private var lastError = [String: Double]()
    private var lastSpread = [String: Double]()
    private(set) var version = 0
    private let lock = NSLock()
    // v4 (2026-11-27): one curve for R, G and B, and constant gains. v3 learned a curve per channel from every block,
    // and the three drifted apart wherever the scene had colour at some brightness: coloured rings and a tint. v3's are
    // merged into one curve; the gains start neutral.
    private static let key = "viewfinderCalibration.v4"
    private static let v3 = "viewfinderCalibration.v3"

    init() {
        if let d = UserDefaults.standard.dictionary(forKey: Self.key) {
            for (k, v) in (d["curves"] as? [String: [Double]]) ?? [:] where v.count == 256 { curves[k] = v.map(Float.init) }
            for (k, v) in (d["gains"] as? [String: [Double]]) ?? [:] where v.count == 3 { gains[k] = SIMD3(v.map(Float.init)) }
            shotCount = d["shots"] as? [String: Int] ?? [:]
            lastError = d["lastError"] as? [String: Double] ?? [:]
        } else if let d = UserDefaults.standard.dictionary(forKey: Self.v3) {
            for (k, v) in (d["tables"] as? [String: [Double]]) ?? [:] where v.count == 768 {
                curves[k] = Self.merged(v.map(Float.init))
            }
            shotCount = d["shots"] as? [String: Int] ?? [:]
            lastError = d["lastError"] as? [String: Double] ?? [:]
            save()
        }
    }

    func shots(_ lens: String) -> Int { lock.lock(); defer { lock.unlock() }; return shotCount[lens] ?? 0 }
    /// How far the viewfinder was from the RAW on the lens's last shot, before learning from it (median EV; + = RAW brighter).
    func lastErrorEV(_ lens: String) -> Double? { lock.lock(); defer { lock.unlock() }; return lastError[lens] }
    /// The spread of that error across the frame (interquartile range, EV): how far apart different areas were.
    func lastSpreadEV(_ lens: String) -> Double? { lock.lock(); defer { lock.unlock() }; return lastSpread[lens] }
    /// The lens's colour gains (EV, R G B), for the log.
    func gainsEV(_ lens: String) -> SIMD3<Float> { lock.lock(); defer { lock.unlock() }; return gains[lens] ?? .zero }

    func reset() {
        lock.lock()
        curves.removeAll(); gains.removeAll(); shotCount.removeAll(); lastError.removeAll(); lastSpread.removeAll(); version += 1
        lock.unlock()
        UserDefaults.standard.removeObject(forKey: Self.key)
    }

    /// A lens's curve; before its first shot, another lens's (the video is processed alike), else the default.
    private func curve(_ lens: String) -> [Float] {
        curves[lens] ?? curves["wide"] ?? curves.values.first ?? defaultViewfinderCurve
    }

    /// The engine's 3 x 256 table: the lens's curve times each channel's gain.
    func makeBuffer(_ device: MTLDevice, lens: String) -> MTLBuffer {
        lock.lock(); defer { lock.unlock() }
        let c = curve(lens), g = gains[lens] ?? .zero
        let t = (0..<3).flatMap { ch in c.map { $0 * pow(2, g[ch]) } }
        return device.makeBuffer(bytes: t, length: t.count * 4, options: .storageModeShared)!
    }

    /// Learns from one shot. `raw`: the DNG; `info`: its decode metadata.
    func learn(from frame: FrameSnapshot, raw url: URL, info: RawInfo, headroomEV: Double, context: CIContext, lens: String) {
        guard let f = CIRAWFilter(imageURL: url) else { return }
        RawDecoder.configureLinear(f)
        f.scaleFactor = Float(160.0 / Double(max(info.width, info.height)))
        guard var img = f.outputImage else { return }
        img = img.transformed(by: CGAffineTransform(translationX: -img.extent.origin.x, y: -img.extent.origin.y))
        let w = Int(img.extent.width), h = Int(img.extent.height)
        guard w > 8, h > 8 else { return }
        var px = [Float](repeating: 0, count: w * h * 4)
        let lin = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        px.withUnsafeMutableBytes { p in
            context.render(img, toBitmap: p.baseAddress!, rowBytes: w * 16, bounds: CGRect(x: 0, y: 0, width: w, height: h),
                           format: .RGBAf, colorSpace: lin)
        }
        let k = Float(pow(2, info.baselineExposure + headroomEV) / info.asShotMultipliers.max())

        // upright grid at the frame's block resolution; grey blocks only, where a colour the video renders differently
        // (or in Display P3) can't pass for a difference in white or brightness
        let gw = frame.rotation == 90 || frame.rotation == 270 ? frame.height : frame.width
        let gh = frame.rotation == 90 || frame.rotation == 270 ? frame.width : frame.height
        var blocks = [(code: SIMD3<Float>, x: SIMD3<Float>)]()
        for j in 1..<(gh - 1) {          // skip the border blocks (framing differences)
            for i in 1..<(gw - 1) {
                let code = frame.upright(i, j, gw, gh)
                guard code.min() > 3, code.max() < 250, code.max() < 1.5 * code.min() else { continue }
                let x0 = i * w / gw, x1 = max(x0 + 1, (i + 1) * w / gw), y0 = j * h / gh, y1 = max(y0 + 1, (j + 1) * h / gh)
                var s = SIMD3<Float>.zero, n: Float = 0, clipped = false
                for y in y0..<y1 { for x in x0..<x1 {
                    let o = (y * w + x) * 4
                    let v = SIMD3(px[o], px[o + 1], px[o + 2])
                    if v.max() > 0.97 { clipped = true }
                    s += v; n += 1
                } }
                guard !clipped, n > 0 else { continue }
                let x = s / n * k
                if x.min() > 1e-5 { blocks.append((code, x)) }
            }
        }
        guard blocks.count >= 15 else { return }
        lock.lock(); defer { lock.unlock() }
        var t = curve(lens), g = gains[lens] ?? .zero
        func at(_ code: Float) -> Float { let i = min(254, Int(code)), f = code - Float(i); return t[i] * (1 - f) + t[i + 1] * f }
        // each block's error per channel (EV) against the current curve and gains
        let errs = blocks.map { b in SIMD3<Float>((0..<3).map { c in log2(b.x[c] / max(at(b.code[c]) * pow(2, g[c]), 1e-12)) }) }
        // the white: how each channel's error differs from its block's mean, the same at every brightness
        var dg = SIMD3<Float>((0..<3).map { c in Self.median(errs.map { $0[c] - $0.sum() / 3 }) })
        dg -= dg.sum() / 3
        // the brightness: what's left, per 8-code bin of each channel's code value
        var buckets = [[Float]](repeating: [], count: 32)
        var errors = [Float]()
        for (b, e) in zip(blocks, errs) {
            for c in 0..<3 {
                buckets[min(31, Int(b.code[c]) / 8)].append(e[c] - dg[c])
                errors.append(e[c])
            }
        }
        let binErr: [Float?] = buckets.map { $0.count >= 6 ? Self.median($0) : nil }
        // smoothed over neighbouring bins (1-2-1, weighted by samples), so no step between levels becomes a ring
        let smooth: [Float?] = (0..<32).map { b in
            guard binErr[b] != nil else { return nil }
            var s: Float = 0, wt: Float = 0
            for (o, kw) in [(-1, Float(1)), (0, 2), (1, 1)] where b + o >= 0 && b + o < 32 {
                guard let e = binErr[b + o] else { continue }
                let q = kw * Float(buckets[b + o].count)
                s += q * e; wt += q
            }
            return s / wt
        }
        let known = (0..<32).filter { smooth[$0] != nil }
        guard !known.isEmpty else { return }
        let n = shotCount[lens] ?? 0
        let rate: Float = n == 0 ? 0.7 : n == 1 ? 0.5 : 0.35       // settle fast on a lens's first shots, then average
        // move `rate` of the way, interpolating the correction between measured bins, constant beyond them
        for v in 0..<256 {
            let pos = (Float(v) - 3.5) / 8
            let lo = known.last(where: { Float($0) <= pos }), hi = known.first(where: { Float($0) >= pos })
            let corr: Float
            switch (lo, hi) {
            case let (l?, h?) where l != h: let a = (pos - Float(l)) / Float(h - l); corr = smooth[l]! * (1 - a) + smooth[h]! * a
            case let (l?, _): corr = smooth[l]!
            case let (_, h?): corr = smooth[h]!
            default: corr = 0
            }
            t[v] *= pow(2, rate * corr)
        }
        Self.makeMonotone(&t)
        g = simd_clamp(g + 0.5 * dg, SIMD3(repeating: -1), SIMD3(repeating: 1))     // halfway: the white varies by scene
        let sorted = errors.sorted()
        lastError[lens] = Double(sorted[sorted.count / 2])
        lastSpread[lens] = Double(sorted[sorted.count * 3 / 4] - sorted[sorted.count / 4])
        curves[lens] = t
        gains[lens] = g
        shotCount[lens, default: 0] += 1
        version += 1
        save()
    }

    private func save() {
        UserDefaults.standard.set(["curves": curves.mapValues { $0.map(Double.init) },
                                   "gains": gains.mapValues { [Double($0.x), Double($0.y), Double($0.z)] },
                                   "shots": shotCount, "lastError": lastError], forKey: Self.key)
    }

    /// One curve from v3's three per-channel tables: their mean in EV from the default curve, smoothed over ±12 codes.
    static func merged(_ tables: [Float]) -> [Float] {
        let d = defaultViewfinderCurve
        let ev = (0..<256).map { v in (0..<3).map { log2(max(tables[$0 * 256 + v], 1e-12) / d[v]) }.reduce(0, +) / 3 }
        var t = (0..<256).map { v -> Float in
            let r = min(12, v, 255 - v)                     // narrower at the ends, so they stay where they were
            let m = ev[(v - r)...(v + r)].reduce(0, +) / Float(2 * r + 1)
            return d[v] * pow(2, m)
        }
        makeMonotone(&t)
        return t
    }

    private static func makeMonotone(_ t: inout [Float]) {
        for v in 1..<t.count { t[v] = max(t[v], t[v - 1] * 1.0001) }
    }

    private static func median(_ v: [Float]) -> Float { v.sorted()[v.count / 2] }
}
