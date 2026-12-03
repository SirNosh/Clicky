import AVFoundation

/// One capture: hands over the DNG, with the place it was taken (GPS) written in when there is one.
final class PhotoCaptureDelegate: NSObject, AVCapturePhotoCaptureDelegate, AVCapturePhotoFileDataRepresentationCustomizer {
    private let done: (Data?, Error?) -> Void
    private let willBegin: ((AVCaptureResolvedPhotoSettings) -> Void)?
    private let gps: [String: Any]?
    private var delivered = false
    init(gps: [String: Any]? = nil, willBegin: ((AVCaptureResolvedPhotoSettings) -> Void)? = nil, done: @escaping (Data?, Error?) -> Void) {
        self.gps = gps
        self.willBegin = willBegin
        self.done = done
    }

    func replacementMetadata(for photo: AVCapturePhoto) -> [String: Any]? {
        var m = photo.metadata
        if let gps { m[kCGImagePropertyGPSDictionary as String] = gps }
        return m
    }

    func photoOutput(_ output: AVCapturePhotoOutput, willBeginCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        willBegin?(resolvedSettings)
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error { finish(nil, error); return }
        guard photo.isRawPhoto, let data = gps == nil ? photo.fileDataRepresentation() : photo.fileDataRepresentation(with: self) else { return }
        finish(data, nil)
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        finish(nil, error ?? (delivered ? nil : NSError(domain: "Clicky", code: 1, userInfo: [NSLocalizedDescriptionKey: "No RAW photo delivered"])))
    }

    private func finish(_ data: Data?, _ error: Error?) {
        guard !delivered else { return }
        delivered = true
        done(data, error)
    }
}
