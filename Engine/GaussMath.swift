import Foundation

/// The engine's blur and noise-field math: OpenCV's Gaussian rule (every blur matches cv2.GaussianBlur) and how a
/// grain noise field of a given size is drawn at any resolution. How fields make grain is the recipe's.
enum GaussMath {
    /// cv2.GaussianBlur's automatic kernel for float images: size cvRound(8 sigma + 1) | 1, normalised.
    static func kernel(sigma: Double) -> [Double] {
        let n = Int((sigma * 8 + 1).rounded(.toNearestOrEven)) | 1
        let half = Double(n - 1) * 0.5
        var k = (0..<n).map { i -> Double in let x = Double(i) - half; return exp(-0.5 * x * x / (sigma * sigma)) }
        let s = k.reduce(0, +)
        for i in k.indices { k[i] /= s }
        return k
    }

    static func convolve(_ a: [Double], _ b: [Double]) -> [Double] {
        var out = [Double](repeating: 0, count: a.count + b.count - 1)
        for i in a.indices { for j in b.indices { out[i + j] += a[i] * b[j] } }
        return out
    }

    /// A grain noise field: white noise blurred with `sigma` output px, times `coef`.
    struct Field {
        let sigma: Double       // blur sigma in output px
        let coef: Double        // to RMS 1 at the 4000 px reference
        let rms1px: Double      // the field's RMS after a further cv2.GaussianBlur(sigma = 1)
    }

    /// The field of `size` (sigma in px at 4000 px wide) in a photo s = W / 4000 times that width. The continuous
    /// field is integrated over each output pixel (a box, about a Gaussian of sigma 1/sqrt(12) px), and its RMS
    /// follows Selwyn's law (RMS ~ 1 / aperture size), so the grain looks the same at any resolution: a 48 MP photo
    /// scaled down matches a 12 MP one. The blurred noise's std is computed exactly from the kernel (2-D separable:
    /// the sum of the squared 1-D weights).
    static func field(size: Double, s: Double) -> Field {
        let t = (size * size + 1 / (12 * s * s)).squareRoot()          // grain + pixel aperture, reference px
        let k = kernel(sigma: t * s)
        let std = k.reduce(0) { $0 + $1 * $1 }
        let coef = (size * size + 1.0 / 12).squareRoot() / t / std
        let seen = convolve(k, kernel(sigma: 1)).reduce(0) { $0 + $1 * $1 }
        return Field(sigma: t * s, coef: coef, rms1px: coef * seen)
    }
}
