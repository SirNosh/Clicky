import AVFoundation
import CoreGraphics

/// What the viewfinder needs from the latest camera frame.
struct FrameMeta {
    var isP3: Bool
    var gains: SIMD3<Float>            // device white-balance gains in use (camera RGB)
    var captureRotation: Int           // the photo's orientation if taken now (degrees clockwise)
    var previewRotation = 90           // how the frame is turned in the (portrait) viewfinder (degrees clockwise)
    var mirrored = false               // and shown mirrored (the selfie camera)
    var lensKey: String                // which lens (calibration and colour model are per lens)

    /// A point in the viewfinder (0..1, upright) -> the same point in the frame, as the viewfinder draws it.
    func framePoint(_ p: CGPoint) -> CGPoint {
        let x = mirrored ? 1 - p.x : p.x, y = p.y
        switch previewRotation {
        case 90: return CGPoint(x: y, y: 1 - x)
        case 180: return CGPoint(x: 1 - x, y: 1 - y)
        case 270: return CGPoint(x: 1 - y, y: x)
        default: return CGPoint(x: x, y: y)
        }
    }
}

/// Latest camera frame, handed from the video queue to the renderer.
final class FrameBox: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: CVPixelBuffer?
    private var meta = FrameMeta(isP3: false, gains: SIMD3(2, 1, 2), captureRotation: 90, lensKey: "wide")
    private var count: UInt64 = 0
    func put(_ b: CVPixelBuffer, _ m: FrameMeta) { lock.lock(); buffer = b; meta = m; count &+= 1; lock.unlock() }
    func get() -> (CVPixelBuffer, FrameMeta)? { latest().map { ($0.0, $0.1) } }
    /// The latest frame, with its number (1, 2, 3, ... as frames arrive).
    func latest() -> (CVPixelBuffer, FrameMeta, UInt64)? {
        lock.lock(); defer { lock.unlock() }
        guard let b = buffer else { return nil }
        return (b, meta, count)
    }
}

/// One of the back cameras, or the front (selfie) camera.
struct Lens: Hashable {
    let id: String                     // AVCaptureDevice.uniqueID
    let key: String                    // "ultrawide" / "wide" / "telephoto" / "front"
    let zoom: Double                   // relative to the main camera: 0.5, 1, 4
    /// 35 mm-equivalent focal length, as Apple labels the iPhone's cameras.
    var mm: Int {
        let known: [Double: Int] = [0.5: 13, 1: 24, 2: 48, 2.5: 65, 3: 77, 4: 100, 5: 120]
        return known[(zoom * 2).rounded() / 2] ?? Int((24 * zoom).rounded())
    }
    var name: String { key == "front" ? "selfie" : "\(mm) mm" }
}

/// A focal length to shoot at: a camera at its own field of view, or (35 and 50 mm) the centre of the main camera's
/// frame, shown in the viewfinder by frame lines and cut from its 48 MP.
struct Zoom: Identifiable, Hashable {
    let lens: Lens
    let mm: Int
    var id: Int { mm }
    /// How much narrower than the lens: 1 at its own focal length, 50 / 24 for 50 mm on the main camera.
    var crop: Double { Double(mm) / Double(lens.mm) }
    var native: Bool { mm == lens.mm }
    /// The camera's zoom (".5x", "1x", "4x"), shown under its own focal length.
    var times: String? {
        guard native else { return nil }
        let s = String(format: "%g", lens.zoom)
        return (s.hasPrefix("0.") ? String(s.dropFirst()) : s) + "x"
    }
}

/// A Center Stage selfie framing.
struct SelfieFraming: Equatable {
    var landscape = false
    var wide = false
}

/// Megapixels the way Apple labels them: 8064 x 6048 (48.8 MP) is "48 MP", 4032 x 3024 (12.2 MP) is "12 MP".
func megapixelLabel(_ w: Int, _ h: Int) -> Int { Int(Double(w) * Double(h) / 1e6) }

enum PhotoResolution: Int {
    case max = 48, standard = 12
}

/// Everything about a shot that is decided at the moment of capture.
struct CaptureContext {
    var date: Date
    var ev: Double                      // the recipe's ev + the exposure dial
    var whiteBalance: String
    var recipe: String                  // the recipe's id: the photo is developed with it, now and on any later edit
    var lensKey: String
    var focal: String                   // "35mm", "Selfie"
    var crop: Double = 1                // > 1: the photo is the centre 1/crop of the frame
    var flash = false                   // the flash fired: the viewfinder frame before it can't be compared with the RAW
    var frame: FrameSnapshot?           // the viewfinder frame at the shutter, for calibration
}
