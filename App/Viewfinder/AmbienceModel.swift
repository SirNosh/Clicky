import ClickyEngine
import Foundation
import simd

/// White-balance ambience in the viewfinder: the recipe's pull toward daylight (RECIPE_AMBIENCE), done like the RAW path
/// (C diag(mix / as-shot) C^-1 in linear sRGB), with each lens's camera model learned from its last DNG.
final class AmbienceModel {
    private var models = [String: (rgbCam: simd_double3x3, daylight: SIMD3<Double>)]()
    private let lock = NSLock()
    private static let key = "ambienceModel.v2"
    // until a lens's first shot: an iPhone 12 Pro's (IMG_1361); the pull is small, the error smaller
    private static let fallback = (rgbCam: simd_double3x3(rows: [SIMD3(1.3843, -0.3267, -0.0576), SIMD3(-0.1847, 1.3895, -0.2048),
                                                                 SIMD3(0.0331, -0.6076, 1.5745)]),
                                   daylight: SIMD3<Double>(2.4537, 1, 1.6666))

    init() {
        for (k, d) in (UserDefaults.standard.dictionary(forKey: Self.key) as? [String: [Double]]) ?? [:] where d.count == 12 {
            models[k] = (simd_double3x3(rows: [SIMD3(d[0], d[1], d[2]), SIMD3(d[3], d[4], d[5]), SIMD3(d[6], d[7], d[8])]),
                         SIMD3(d[9], d[10], d[11]))
        }
    }

    func learn(_ info: RawInfo, lens: String) {
        guard let (C, day) = info.cameraModel else { return }
        lock.lock(); defer { lock.unlock() }
        models[lens] = (C, day)
        var all = [String: [Double]]()
        for (k, m) in models {
            var d = [Double]()
            for i in 0..<3 { d += [m.rgbCam[0][i], m.rgbCam[1][i], m.rgbCam[2][i]] }
            all[k] = d + [m.daylight.x, m.daylight.y, m.daylight.z]
        }
        UserDefaults.standard.set(all, forKey: Self.key)
    }

    func matrix(gains g: SIMD3<Float>, ambience: Double, lens: String) -> simd_double3x3 {
        lock.lock(); let m = models[lens] ?? Self.fallback; lock.unlock()
        let mAs = SIMD3<Double>(Double(g.x), Double(g.y), Double(g.z)) / Double(g.y)
        guard mAs.min() > 0 else { return matrix_identity_double3x3 }
        let mix = (1 - ambience) * mAs + ambience * m.daylight
        return m.rgbCam * simd_double3x3(diagonal: mix / mAs) * m.rgbCam.inverse
    }
}
