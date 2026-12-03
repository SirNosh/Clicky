import CoreImage
import Foundation
import ImageIO
import simd

/// What developing needs from a DNG: its exposure, white balance and colour model.
public struct RawInfo {
    public var baselineExposure: Double
    /// AsShotNeutral (camera RGB of the as-shot white), G = 1.
    public var asShotNeutral: SIMD3<Double>
    /// ColorMatrix for D65 (XYZ -> camera), row-major; LibRaw uses ColorMatrix2.
    public var colorMatrixD65: [Double]?
    /// AnalogBalance: gains already applied to the stored values (iPhone 17 Pro ProRAW stores white-balanced data,
    /// AsShotNeutral (1, 1, 1), with the as-shot gains here). LibRaw folds it into the camera matrix.
    public var analogBalance = SIMD3<Double>(1, 1, 1)
    /// Oriented output size of the decode.
    public var width: Int
    public var height: Int

    /// As-shot white-balance multipliers, G = 1 (LibRaw camera_whitebalance / G).
    public var asShotMultipliers: SIMD3<Double> {
        let n = asShotNeutral
        return SIMD3(n.y / n.x, 1, n.y / n.z)
    }

    /// LibRaw's rgb_cam (white-balanced camera -> linear sRGB) and daylight multipliers (pre_mul / G), from the D65
    /// ColorMatrix as dcraw's cam_xyz_coeff builds them, without AnalogBalance: multipliers in the sensor's own terms,
    /// which is also how the camera reports its white-balance gains. nil without a colour matrix.
    public var cameraModel: (rgbCam: simd_double3x3, daylight: SIMD3<Double>)? {
        guard let cm = colorMatrixD65, cm.count == 9 else { return nil }
        let xyzRGB = simd_double3x3(rows: [SIMD3(0.412453, 0.357580, 0.180423),
                                           SIMD3(0.212671, 0.715160, 0.072169),
                                           SIMD3(0.019334, 0.119193, 0.950227)])
        let camXYZ = simd_double3x3(rows: [SIMD3(cm[0], cm[1], cm[2]), SIMD3(cm[3], cm[4], cm[5]), SIMD3(cm[6], cm[7], cm[8])])
        let camRGB = camXYZ * xyzRGB
        var rows = [SIMD3<Double>]()
        var preMul = SIMD3<Double>()
        for i in 0..<3 {
            let r = SIMD3(camRGB[0][i], camRGB[1][i], camRGB[2][i])   // row i (simd matrices are column-major)
            let num = r.sum()
            rows.append(r / num)
            preMul[i] = 1 / num
        }
        return (simd_double3x3(rows: rows).inverse, preMul / preMul.y)
    }

    /// The decode transform the look kernel applies to Apple's linear decode (sRGB primaries, as shot):
    ///   x = M * rgb * scale
    /// M mixes the as-shot and daylight multipliers by `ambience` in camera space (C diag(mix / as-shot) C^-1), and
    /// scale = 2^(BE + headroom + ev) / max(as-shot multipliers): LibRaw's output is Apple's divided by its largest
    /// multiplier, and the engine keeps LibRaw's exposure, so a recipe can be checked against a LibRaw-based reference.
    public func inputTransform(ev: Double, ambience: Double, headroomEV: Double) -> (matrix: simd_double3x3, scale: Double) {
        let mAs = asShotMultipliers
        var M = matrix_identity_double3x3
        if ambience != 0, let (C, daySensor) = cameraModel {
            // LibRaw's daylight multipliers are relative to the stored values: AnalogBalance divides them out
            let ab = analogBalance / analogBalance.y
            let day = daySensor / ab
            let mix = (1 - ambience) * mAs + ambience * (day / day.y)
            M = C * simd_double3x3(diagonal: mix / mAs) * C.inverse
        }
        return (M, pow(2, baselineExposure + headroomEV + ev) / mAs.max())
    }

    /// The camera-RGB (stored values) of a white with CIE xy chromaticity, G = 1: XYZ -> camera through
    /// diag(AnalogBalance) * ColorMatrix (the DNG reference model), for files without AsShotNeutral.
    func neutral(forChromaticity x: Double, _ y: Double) -> SIMD3<Double>? {
        guard let cm = colorMatrixD65, cm.count == 9, y > 0 else { return nil }
        let xyz = SIMD3(x / y, 1, (1 - x - y) / y)
        let camXYZ = simd_double3x3(rows: [SIMD3(cm[0], cm[1], cm[2]), SIMD3(cm[3], cm[4], cm[5]), SIMD3(cm[6], cm[7], cm[8])])
        let n = simd_double3x3(diagonal: analogBalance) * camXYZ * xyz
        return n.y > 0 ? n / n.y : nil
    }
}

public enum RawDecoder {
    /// Apple's RAW decoder set to a linear, unprocessed development: no tone curve, no local tone map, no gamut
    /// mapping, no sharpening or noise reduction, exposure 0. Verified against LibRaw on ProRAW (a full
    /// develop: 99.9% of pixels within 3 levels). Not linear for Bayer DNGs: those need LibRaw.
    public static func linearFilter(url: URL) throws -> (CIRAWFilter, RawInfo) {
        guard let f = CIRAWFilter(imageURL: url) else { throw LookEngineError.decodeFailed("CIRAWFilter can't open \(url.lastPathComponent)") }
        let be = Double(f.baselineExposure)
        configureLinear(f)
        let asShotXY = f.neutralChromaticity                    // the filter's as-shot white, before we change anything
        guard let img = f.outputImage else { throw LookEngineError.decodeFailed("no output image") }
        var info = RawInfo(baselineExposure: be, asShotNeutral: SIMD3(1, 1, 1), colorMatrixD65: nil,
                           width: Int(img.extent.width.rounded()), height: Int(img.extent.height.rounded()))
        var haveNeutral = false
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let dng = props[kCGImagePropertyDNGDictionary] as? [CFString: Any] {
            if let n = (dng[kCGImagePropertyDNGAsShotNeutral] as? [NSNumber])?.map(\.doubleValue), n.count == 3, n.allSatisfy({ $0 > 0 }) {
                info.asShotNeutral = SIMD3(n[0] / n[1], 1, n[2] / n[1])
                haveNeutral = true
            }
            if let ab = (dng[kCGImagePropertyDNGAnalogBalance] as? [NSNumber])?.map(\.doubleValue), ab.count == 3, ab.allSatisfy({ $0 > 0 }) {
                info.analogBalance = SIMD3(ab[0], ab[1], ab[2])
            }
            let m1 = (dng[kCGImagePropertyDNGColorMatrix1] as? [NSNumber])?.map(\.doubleValue)
            let m2 = (dng[kCGImagePropertyDNGColorMatrix2] as? [NSNumber])?.map(\.doubleValue)
            let i1 = (dng[kCGImagePropertyDNGCalibrationIlluminant1] as? NSNumber)?.intValue
            let i2 = (dng[kCGImagePropertyDNGCalibrationIlluminant2] as? NSNumber)?.intValue
            info.colorMatrixD65 = (i1 == 21 && i2 != 21) ? m1 : (m2 ?? m1)     // 21 = D65
        }
        if !haveNeutral {
            // no AsShotNeutral: the as-shot white Core Image reads from the file (AsShotWhiteXY or its own default)
            guard let n = info.neutral(forChromaticity: Double(asShotXY.x), Double(asShotXY.y)) else {
                throw LookEngineError.decodeFailed("no as-shot white balance in \(url.lastPathComponent)")
            }
            info.asShotNeutral = n
        }
        return (f, info)
    }

    /// The DNG with its orientation mirrored left-right (EXIF 1 <-> 2, 3 <-> 4, 5 <-> 6, 7 <-> 8), so it shows, and
    /// develops, as its mirror image: a selfie as the viewfinder showed it. nil without an orientation tag.
    public static func mirrored(dng: Data) -> Data? {
        var b = [UInt8](dng)
        guard b.count > 8, b[0] == b[1], b[0] == 0x49 || b[0] == 0x4D else { return nil }      // TIFF: "II" or "MM"
        let little = b[0] == 0x49
        func read(_ o: Int, _ n: Int) -> Int {
            (0..<n).reduce(0) { v, i in little ? v | Int(b[o + i]) << (8 * i) : v << 8 | Int(b[o + i]) }
        }
        let ifd = read(4, 4)
        guard ifd + 2 <= b.count else { return nil }
        for i in 0..<read(ifd, 2) {
            let e = ifd + 2 + 12 * i
            guard e + 12 <= b.count else { return nil }
            guard read(e, 2) == 0x0112 else { continue }                // Orientation: one SHORT, stored in the entry
            let m = [1: 2, 2: 1, 3: 4, 4: 3, 5: 6, 6: 5, 7: 8, 8: 7][read(e + 8, 2)] ?? 2
            b[e + 8] = UInt8(little ? m & 0xFF : m >> 8)
            b[e + 9] = UInt8(little ? m >> 8 : m & 0xFF)
            return Data(b)
        }
        return nil
    }

    public static func configureLinear(_ f: CIRAWFilter) {
        f.baselineExposure = 0
        f.exposure = 0
        f.boostAmount = 0
        f.boostShadowAmount = 0
        f.shadowBias = 0
        f.localToneMapAmount = 0
        f.extendedDynamicRangeAmount = 0
        f.isGamutMappingEnabled = false
        if f.isContrastSupported { f.contrastAmount = 0 }
        if f.isSharpnessSupported { f.sharpnessAmount = 0 }
        if f.isDetailSupported { f.detailAmount = 0 }
        if f.isLuminanceNoiseReductionSupported { f.luminanceNoiseReductionAmount = 0 }
        if f.isColorNoiseReductionSupported { f.colorNoiseReductionAmount = 0 }
        if f.isMoireReductionSupported { f.moireReductionAmount = 0 }
    }
}
