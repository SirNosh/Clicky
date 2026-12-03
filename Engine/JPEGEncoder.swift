import CoreGraphics
import Foundation

/// Baseline JPEG writer for Clicky's output: 8-bit sRGB, quality 95 with libjpeg's quality
/// scaling of the standard tables, 4:4:4 (no chroma subsampling) and an embedded sRGB ICC profile.
/// Apple's ImageIO only writes 4:4:4 at quality 1.0, and omits the sRGB profile, hence this encoder.
public enum JPEGEncoder {
    public static func encode(rgba: [UInt8], width: Int, height: Int, quality: Int = 95,
                              icc: Data? = CGColorSpace(name: CGColorSpace.sRGB)?.copyICCData() as Data?) -> Data {
        let qY = scaledTable(stdLuminance, quality), qC = scaledTable(stdChrominance, quality)
        let bw = (width + 7) / 8, bh = (height + 7) / 8
        let dcY = HuffTable(dcLumBits, dcVals), acY = HuffTable(acLumBits, acLumVals)
        let dcC = HuffTable(dcChromBits, dcVals), acC = HuffTable(acChromBits, acChromVals)
        // Every row of 8x8 blocks is an independent restart interval: colour conversion, DCT, quantisation and Huffman
        // coding of each row run in parallel on all CPU cores; the rows are joined with RSTn markers (DRI = blocks/row).
        let rows = UnsafeMutablePointer<[UInt8]>.allocate(capacity: bh)
        rows.initialize(repeating: [], count: bh)
        defer { rows.deinitialize(count: bh); rows.deallocate() }
        let dct = dctMatrix
        let qYr = qY.map { 1 / Float($0) }, qCr = qC.map { 1 / Float($0) }
        rgba.withUnsafeBufferPointer { px in
            let pxBase = px.baseAddress!
            DispatchQueue.concurrentPerform(iterations: bh) { by in
                let blk = UnsafeMutablePointer<Float>.allocate(capacity: 3 * 64)
                let tmp = UnsafeMutablePointer<Float>.allocate(capacity: 64)
                let coef = UnsafeMutablePointer<Int16>.allocate(capacity: 64)
                defer { blk.deallocate(); tmp.deallocate(); coef.deallocate() }
                var w = BitWriter()
                w.bytes.reserveCapacity(bw * 3 * 48)
                var prev = (0, 0, 0)
                for bx in 0..<bw {
                    for y in 0..<8 {
                        let sy = min(by * 8 + y, height - 1)
                        for x in 0..<8 {
                            let sx = min(bx * 8 + x, width - 1)
                            let p = pxBase + (sy * width + sx) * 4
                            let r = Float(p[0]), g = Float(p[1]), b = Float(p[2])
                            blk[y * 8 + x] = 0.299 * r + 0.587 * g + 0.114 * b - 128
                            blk[64 + y * 8 + x] = -0.168736 * r - 0.331264 * g + 0.5 * b
                            blk[128 + y * 8 + x] = 0.5 * r - 0.418688 * g - 0.081312 * b
                        }
                    }
                    for c in 0..<3 {
                        let src = blk + c * 64
                        // tmp = D * blk ; F = tmp * D^T
                        for u in 0..<8 { for x in 0..<8 {
                            var s: Float = 0
                            for y in 0..<8 { s += dct[u * 8 + y] * src[y * 8 + x] }
                            tmp[u * 8 + x] = s
                        } }
                        let qr = c == 0 ? qYr : qCr
                        for i in 0..<64 {
                            let n = zigzag[i], u = n / 8, v = n % 8
                            var s: Float = 0
                            for x in 0..<8 { s += tmp[u * 8 + x] * dct[v * 8 + x] }
                            // baseline JPEG codes at most 10-bit AC / 11-bit DC magnitudes (libjpeg's MAX_COEF_BITS)
                            let lim: Float = i == 0 ? 2047 : 1023
                            coef[i] = Int16(max(-lim, min(lim, (s * qr[n]).rounded())))
                        }
                        switch c {
                        case 0: encodeBlock(coef, &prev.0, dcY, acY, &w)
                        case 1: encodeBlock(coef, &prev.1, dcC, acC, &w)
                        default: encodeBlock(coef, &prev.2, dcC, acC, &w)
                        }
                    }
                }
                w.flush()
                rows[by] = w.bytes
            }
        }

        var d = Data()
        d.reserveCapacity((0..<bh).reduce(0) { $0 + rows[$1].count } + 2 * bh + 4096)
        func marker(_ m: UInt8, _ payload: [UInt8]) {
            d.append(contentsOf: [0xFF, m, UInt8((payload.count + 2) >> 8), UInt8((payload.count + 2) & 0xFF)])
            d.append(contentsOf: payload)
        }
        d.append(contentsOf: [0xFF, 0xD8])
        marker(0xE0, Array("JFIF".utf8) + [0, 1, 1, 0, 0, 1, 0, 1, 0, 0])
        if let icc, icc.count <= 65519 {
            marker(0xE2, Array("ICC_PROFILE".utf8) + [0, 1, 1] + [UInt8](icc))
        }
        marker(0xDB, [0] + zigzag.map { UInt8(qY[$0]) } + [1] + zigzag.map { UInt8(qC[$0]) })
        marker(0xC0, [8, UInt8(height >> 8), UInt8(height & 0xFF), UInt8(width >> 8), UInt8(width & 0xFF), 3,
                      1, 0x11, 0, 2, 0x11, 1, 3, 0x11, 1])
        marker(0xC4, [0x00] + dcLumBits + dcVals + [0x10] + acLumBits + acLumVals
                   + [0x01] + dcChromBits + dcVals + [0x11] + acChromBits + acChromVals)
        marker(0xDD, [UInt8(bw >> 8), UInt8(bw & 0xFF)])          // restart interval: one row of blocks
        marker(0xDA, [3, 1, 0x00, 2, 0x11, 3, 0x11, 0, 63, 0])
        for by in 0..<bh {
            d.append(contentsOf: rows[by])
            if by < bh - 1 { d.append(contentsOf: [0xFF, 0xD0 + UInt8(by % 8)]) }
        }
        d.append(contentsOf: [0xFF, 0xD9])
        return d
    }

    // ------------------------------------------------------------ tables (ITU T.81 Annex K, libjpeg)
    static let stdLuminance: [Int] = [16, 11, 10, 16, 24, 40, 51, 61, 12, 12, 14, 19, 26, 58, 60, 55,
                                      14, 13, 16, 24, 40, 57, 69, 56, 14, 17, 22, 29, 51, 87, 80, 62,
                                      18, 22, 37, 56, 68, 109, 103, 77, 24, 35, 55, 64, 81, 104, 113, 92,
                                      49, 64, 78, 87, 103, 121, 120, 101, 72, 92, 95, 98, 112, 100, 103, 99]
    static let stdChrominance: [Int] = [17, 18, 24, 47, 99, 99, 99, 99, 18, 21, 26, 66, 99, 99, 99, 99,
                                        24, 26, 56, 99, 99, 99, 99, 99, 47, 66, 99, 99, 99, 99, 99, 99,
                                        99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99,
                                        99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99]
    static let zigzag: [Int] = [0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, 12, 19, 26, 33, 40, 48, 41, 34,
                                27, 20, 13, 6, 7, 14, 21, 28, 35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
                                58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63]
    static let dcLumBits: [UInt8] = [0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0]
    static let dcChromBits: [UInt8] = [0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0]
    static let dcVals: [UInt8] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11]
    static let acLumBits: [UInt8] = [0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 0x7d]
    static let acLumVals: [UInt8] = [
        0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12, 0x21, 0x31, 0x41, 0x06, 0x13, 0x51, 0x61, 0x07,
        0x22, 0x71, 0x14, 0x32, 0x81, 0x91, 0xa1, 0x08, 0x23, 0x42, 0xb1, 0xc1, 0x15, 0x52, 0xd1, 0xf0,
        0x24, 0x33, 0x62, 0x72, 0x82, 0x09, 0x0a, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x25, 0x26, 0x27, 0x28,
        0x29, 0x2a, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49,
        0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69,
        0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89,
        0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7,
        0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3, 0xc4, 0xc5,
        0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda, 0xe1, 0xe2,
        0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf1, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8,
        0xf9, 0xfa]
    static let acChromBits: [UInt8] = [0, 2, 1, 2, 4, 4, 3, 4, 7, 5, 4, 4, 0, 1, 2, 0x77]
    static let acChromVals: [UInt8] = [
        0x00, 0x01, 0x02, 0x03, 0x11, 0x04, 0x05, 0x21, 0x31, 0x06, 0x12, 0x41, 0x51, 0x07, 0x61, 0x71,
        0x13, 0x22, 0x32, 0x81, 0x08, 0x14, 0x42, 0x91, 0xa1, 0xb1, 0xc1, 0x09, 0x23, 0x33, 0x52, 0xf0,
        0x15, 0x62, 0x72, 0xd1, 0x0a, 0x16, 0x24, 0x34, 0xe1, 0x25, 0xf1, 0x17, 0x18, 0x19, 0x1a, 0x26,
        0x27, 0x28, 0x29, 0x2a, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48,
        0x49, 0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68,
        0x69, 0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87,
        0x88, 0x89, 0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5,
        0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3,
        0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda,
        0xe2, 0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8,
        0xf9, 0xfa]

    /// libjpeg jpeg_quality_scaling + jpeg_add_quant_table (force_baseline).
    static func scaledTable(_ base: [Int], _ quality: Int) -> [Int] {
        let q = min(max(quality, 1), 100)
        let scale = q < 50 ? 5000 / q : 200 - 2 * q
        return base.map { min(max(($0 * scale + 50) / 100, 1), 255) }
    }

    /// Orthonormal 8-point DCT-II matrix, D[u][x] = c(u)/2 cos((2x+1) u pi / 16).
    static let dctMatrix: [Float] = (0..<64).map { i in
        let u = i / 8, x = i % 8
        let c = u == 0 ? 1 / 2.0.squareRoot() : 1.0
        return Float(c / 2 * cos(Double(2 * x + 1) * Double(u) * Double.pi / 16))
    }

    struct HuffTable {
        var code = [UInt32](repeating: 0, count: 256)
        var len = [Int](repeating: 0, count: 256)
        init(_ bits: [UInt8], _ vals: [UInt8]) {
            precondition(bits.reduce(0) { $0 + Int($1) } == vals.count)
            var c: UInt32 = 0, k = 0
            for l in 1...16 {
                for _ in 0..<Int(bits[l - 1]) { code[Int(vals[k])] = c; len[Int(vals[k])] = l; c += 1; k += 1 }
                c <<= 1
            }
        }
    }

    struct BitWriter {
        var bytes = [UInt8]()
        var acc: UInt32 = 0
        var n = 0
        mutating func put(_ value: UInt32, _ length: Int) {
            guard length > 0 else { return }
            acc = (acc << UInt32(length)) | (value & ((1 << UInt32(length)) - 1))
            n += length
            while n >= 8 {
                let b = UInt8((acc >> UInt32(n - 8)) & 0xFF)
                bytes.append(b)
                if b == 0xFF { bytes.append(0) }
                n -= 8
            }
            acc &= (1 << UInt32(n)) - 1
        }
        mutating func flush() { if n > 0 { put((1 << UInt32(8 - n)) - 1, 8 - n) } }
    }

    @inline(__always) static func magnitude(_ v: Int) -> (Int, UInt32) {
        if v == 0 { return (0, 0) }
        let a = abs(v)
        let cat = Int.bitWidth - a.leadingZeroBitCount
        return (cat, v > 0 ? UInt32(v) : UInt32(v + (1 << cat) - 1))
    }

    static func encodeBlock(_ c: UnsafePointer<Int16>, _ prev: inout Int, _ dc: HuffTable, _ ac: HuffTable, _ w: inout BitWriter) {
        let diff = Int(c[0]) - prev
        prev = Int(c[0])
        let (cat, bits) = magnitude(diff)
        w.put(dc.code[cat], dc.len[cat])
        w.put(bits, cat)
        var run = 0
        for k in 1..<64 {
            let v = Int(c[k])
            if v == 0 { run += 1; continue }
            while run > 15 { w.put(ac.code[0xF0], ac.len[0xF0]); run -= 16 }
            let (cat, bits) = magnitude(v)
            let sym = (run << 4) | cat
            w.put(ac.code[sym], ac.len[sym])
            w.put(bits, cat)
            run = 0
        }
        if run > 0 { w.put(ac.code[0], ac.len[0]) }
    }
}
