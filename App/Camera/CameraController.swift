import AVFoundation
import ClickyEngine
import Observation
import UIKit

/// The camera: the capture session on the back cameras (focal lengths) and the selfie camera, focus, exposure and white
/// balance, and ProRAW capture. Its frames go to the viewfinder (`frames`), its photos to `onPhoto`.
@Observable
final class CameraController: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    enum WhiteBalance: String, CaseIterable, Identifiable {
        case auto = "Auto", daylight = "Daylight", cloudy = "Cloudy", shade = "Shade", tungsten = "Tungsten",
             fluorescent = "Fluorescent", custom = "Kelvin"
        var id: String { rawValue }
        var presetKelvin: Double? {
            switch self {
            case .daylight: return 5500
            case .cloudy: return 6500
            case .shade: return 7500
            case .tungsten: return 3200
            case .fluorescent: return 4000
            default: return nil
            }
        }
    }

    // ---- UI state (main thread)
    var status = "Starting camera…"
    var ready = false
    /// The exposure dial, in EV, on top of the recipe's own default.
    var exposure: Double = 0
    var whiteBalance: WhiteBalance = .auto { didSet { applyWhiteBalance() } }
    var kelvin: Double = 5500 { didSet { if whiteBalance == .custom { applyWhiteBalance() } } }
    var tint: Double = 0 { didSet { if whiteBalance == .custom { applyWhiteBalance() } } }
    /// What auto white balance is doing right now (K), for display.
    var currentKelvin: Double = 0
    var reticle: CGPoint?               // normalised upright viewfinder coordinates
    var locked = false
    var formatInfo = ""
    var zooms: [Zoom] = []
    /// The back focal length (kept while the selfie camera is in use).
    var zoom: Zoom?
    var switching = false
    /// The selfie camera is in use. With Center Stage it frames portrait or landscape (with the phone upright), normal
    /// or zoomed out (wide): the rotate and zoom-out buttons pick, and with Auto on the camera does too, widening and
    /// turning to landscape when more people are in the frame. Its photos are mirrored, as the viewfinder shows them.
    var selfie = false
    var selfieAvailable = false
    var centerStage = false
    var selfieWide = false
    var selfieLandscape = false
    var selfieAuto = CameraController.savedSelfieAuto {
        didSet {
            UserDefaults.standard.set(selfieAuto, forKey: "selfieAuto")
            let on = selfieAuto
            sessionQueue.async { self.autoFraming = on; self.followRecommendation() }
        }
    }
    private static var savedSelfieAuto: Bool { UserDefaults.standard.object(forKey: "selfieAuto") as? Bool ?? true }
    var resolution: PhotoResolution = PhotoResolution(rawValue: UserDefaults.standard.integer(forKey: "resolution")) ?? .max {
        didSet {
            UserDefaults.standard.set(resolution.rawValue, forKey: "resolution")
            if !selfie, let l = zoom?.lens { switchLens(l) }
        }
    }
    /// The RAW size the current camera delivers.
    var photoSize = CMVideoDimensions(width: 0, height: 0)
    /// A short note shown over the viewfinder (cleared by the screen).
    var notice: String?
    /// Flash on / off (off by default). The back cameras share one flash.
    var flash = false
    var flashAvailable = false
    /// Shots between the shutter and the RAW's arrival (a 48 MP ProRAW takes about 2 s), for the busy indicator.
    var capturing = 0

    /// > 1: the photo is the centre 1/crop of the camera's frame (35 and 50 mm).
    var photoCrop: Double { selfie ? 1 : zoom?.crop ?? 1 }
    /// The photo's shape in the viewfinder (width / height): 3:4, or 4:3 for a landscape selfie.
    var frameAspect: CGFloat { selfie && selfieLandscape ? 4.0 / 3.0 : 3.0 / 4.0 }

    /// The photo's size at the current focal length.
    var photoMegapixels: Int {
        megapixelLabel(Int(Double(photoSize.width) / photoCrop), Int(Double(photoSize.height) / photoCrop))
    }

    // ---- shared with the renderer and the processor
    @ObservationIgnored let frames = FrameBox()
    @ObservationIgnored let session = AVCaptureSession()
    @ObservationIgnored let location = PhotoLocation()             // for the photos' location tag
    @ObservationIgnored var onPhoto: ((Data, CaptureContext) -> Void)?
    @ObservationIgnored var lookEV: Double = 0                      // the selected recipe's exposure
    @ObservationIgnored var recipeID = ""

    @ObservationIgnored private let sessionQueue = DispatchQueue(label: "clicky.session")
    @ObservationIgnored private let videoQueue = DispatchQueue(label: "clicky.video", qos: .userInteractive)
    @ObservationIgnored private var device: AVCaptureDevice?
    @ObservationIgnored private var input: AVCaptureDeviceInput?
    @ObservationIgnored private var devices = [String: AVCaptureDevice]()
    @ObservationIgnored private var lensKeyNow = "wide"
    @ObservationIgnored private var previewRotationNow = 90
    @ObservationIgnored private var frontLens: Lens?
    @ObservationIgnored private var selfieZooms: (normal: CGFloat, wide: CGFloat)?
    @ObservationIgnored private var framing: NSKeyValueObservation?
    @ObservationIgnored private var selfieNow = SelfieFraming()       // the selfie camera's framing, and Center Stage's pick
    @ObservationIgnored private var recommended: SelfieFraming?
    @ObservationIgnored private var autoFraming = CameraController.savedSelfieAuto
    @ObservationIgnored private let photoOutput = AVCapturePhotoOutput()
    @ObservationIgnored private let videoOutput = AVCaptureVideoDataOutput()
    @ObservationIgnored private var rotation: AVCaptureDevice.RotationCoordinator?
    @ObservationIgnored private var inFlight = [Int64: PhotoCaptureDelegate]()
    @ObservationIgnored private var subjectObserver: NSObjectProtocol?
    @ObservationIgnored private var lastKelvinUpdate = Date.distantPast
    @ObservationIgnored private var configured = false

    // ------------------------------------------------------------ session
    func start() {
        AVCaptureDevice.requestAccess(for: .video) { ok in
            guard ok else { DispatchQueue.main.async { self.status = "Camera access is off. Turn it on in Settings › Clicky." }; return }
            DispatchQueue.main.async { self.location.start() }      // after the camera's, iOS asks about location once
            self.sessionQueue.async {
                if !self.configured { self.configureSession() }
                if !self.session.isRunning { self.session.startRunning() }
            }
        }
    }

    func stop() {
        location.stop()
        sessionQueue.async { if self.session.isRunning { self.session.stopRunning() } }
    }

    /// Stops once photos already taken have arrived (a 48 MP RAW comes about 2 s after the shutter), at most after
    /// `limit` seconds; then `done` (main queue).
    func stop(afterCaptures limit: TimeInterval, then done: @escaping () -> Void) {
        let until = Date().addingTimeInterval(limit)
        func check() {
            if capturing == 0 || Date() > until { stop(); done() }
            else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: check) }
        }
        check()
    }

    /// Outputs once, the focal lengths, then the main camera. The cameras' zooms relative to the main one come from the
    /// triple camera's switch-over factors (0.5x, 1x, 4x on iPhone 17 Pro).
    private func configureSession() {
        configured = true
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInUltraWideCamera, .builtInWideAngleCamera, .builtInTelephotoCamera],
                                                     mediaType: .video, position: .back).devices
        let key: (AVCaptureDevice) -> String = { d in
            d.deviceType == .builtInUltraWideCamera ? "ultrawide" : d.deviceType == .builtInTelephotoCamera ? "telephoto" : "wide"
        }
        var zoom = [String: Double]()
        if let triple = AVCaptureDevice.default(.builtInTripleCamera, for: .video, position: .back),
           triple.constituentDevices.count == 3, triple.virtualDeviceSwitchOverVideoZoomFactors.count == 2 {
            let f = triple.virtualDeviceSwitchOverVideoZoomFactors.map { $0.doubleValue }      // relative to the ultra wide
            zoom = ["ultrawide": 1 / f[0], "wide": 1, "telephoto": f[1] / f[0]]
        } else if let wide = found.first(where: { $0.deviceType == .builtInWideAngleCamera }) {
            let t = { (d: AVCaptureDevice) in tan(Double(d.activeFormat.videoFieldOfView) * .pi / 360) }
            for d in found { zoom[key(d)] = t(wide) / t(d) }
        }
        let lenses = found.map { d in
            devices[d.uniqueID] = d
            return Lens(id: d.uniqueID, key: key(d), zoom: zoom[key(d)] ?? 1)
        }
        // the selfie camera: Center Stage's ultra wide where there is one
        if let d = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .front)
            ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) {
            devices[d.uniqueID] = d
            frontLens = Lens(id: d.uniqueID, key: "front", zoom: 1)
        }
        // each camera's own focal length, plus 35 and 50 mm from the main camera (when shorter than the next camera)
        var stops = lenses.map { Zoom(lens: $0, mm: $0.mm) }
        if let main = lenses.first(where: { $0.key == "wide" }) {
            let next = lenses.filter { $0.zoom > main.zoom }.map(\.mm).min() ?? .max
            stops += [35, 50].filter { $0 > main.mm && $0 < next }.map { Zoom(lens: main, mm: $0) }
        }
        stops.sort { $0.mm < $1.mm }

        session.beginConfiguration()
        session.sessionPreset = .photo
        session.automaticallyConfiguresCaptureDeviceForWideColor = false
        if session.canAddOutput(photoOutput) { session.addOutput(photoOutput) }
        if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
        session.commitConfiguration()
        photoOutput.maxPhotoQualityPrioritization = .quality

        let first = stops.first { $0.native && $0.lens.key == "wide" } ?? stops.first
        let front = frontLens != nil
        DispatchQueue.main.async { self.zooms = stops; self.zoom = first; self.selfieAvailable = front }
        if let first { useLens(first.lens) } else { DispatchQueue.main.async { self.status = "No back camera" } }
    }

    /// Picks a focal length: 35 and 50 mm only move the frame lines; the others switch camera.
    func select(_ z: Zoom) {
        guard z != zoom, !switching else { return }
        let otherLens = z.lens != zoom?.lens
        zoom = z
        if otherLens { switchLens(z.lens) }
    }

    /// Switches between the back cameras (at the last focal length) and the selfie camera.
    func flip() {
        guard !switching, let l = selfie ? zoom?.lens : frontLens else { return }
        selfie.toggle()
        switchLens(l)
    }

    /// The selfie camera's zoom-out and rotate buttons (Center Stage): wider or normal, landscape or portrait.
    func toggleSelfieWide() { setSelfie(SelfieFraming(landscape: selfieLandscape, wide: !selfieWide)) }
    func toggleSelfieLandscape() { setSelfie(SelfieFraming(landscape: !selfieLandscape, wide: selfieWide)) }

    private func setSelfie(_ f: SelfieFraming) {
        guard selfie, centerStage, !switching else { return }
        selfieWide = f.wide
        selfieLandscape = f.landscape
        sessionQueue.async { self.frameSelfie(f) }
    }

    private func switchLens(_ l: Lens) {
        switching = true
        sessionQueue.async { self.useLens(l) }
    }

    /// On the session queue: the lens's input, ProRAW at its native size (or 12 MP), and our capture settings.
    private func useLens(_ l: Lens) {
        guard let dev = devices[l.id] else { return }
        stopFraming()
        session.beginConfiguration()
        if let cur = input { session.removeInput(cur) }
        guard let newInput = try? AVCaptureDeviceInput(device: dev), session.canAddInput(newInput) else {
            if let cur = input, session.canAddInput(cur) { session.addInput(cur) }
            session.commitConfiguration()
            DispatchQueue.main.async { self.switching = false; self.status = "Can't use the \(l.name) camera" }
            return
        }
        session.addInput(newInput)
        input = newInput
        let raw = photoOutput.isAppleProRAWSupported
        photoOutput.isAppleProRAWEnabled = raw
        let sizes = dev.activeFormat.supportedMaxPhotoDimensions.sorted { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }
        let pick = resolution == .max ? sizes.last : (sizes.first { $0.width == 4032 && $0.height == 3024 } ?? sizes.first)
        if let pick { photoOutput.maxPhotoDimensions = pick }
        do {
            try dev.lockForConfiguration()
            if dev.activeFormat.supportedColorSpaces.contains(.sRGB) { dev.activeColorSpace = .sRGB }
            // Global tone mapping stays off: with it on, iOS switches off its multi-frame merging for photos and
            // delivers 12 MP RAWs only, in any light (measured on iPhone 17 Pro, 2026-11-17).
            if dev.activeFormat.isGlobalToneMappingSupported { dev.isGlobalToneMappingEnabled = false }
            if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
            if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
            dev.isSubjectAreaChangeMonitoringEnabled = true
            dev.unlockForConfiguration()
        } catch {
            NSLog("Clicky: lockForConfiguration failed: %@", "\(error)")
        }
        if let c = videoOutput.connection(with: .video) {     // frames in the camera's own orientation, unmirrored, like its RAWs
            if c.isVideoRotationAngleSupported(0) { c.videoRotationAngle = 0 }
            if c.isVideoMirroringSupported { c.automaticallyAdjustsVideoMirroring = false; c.isVideoMirrored = false }
        }
        if #available(iOS 26.0, *), l.key == "front", let m = dev.smartFramingMonitor {    // Apple: before the session runs
            m.enabledFramings = m.supportedFramings.filter { [.ratio4x3, .ratio3x4].contains($0.aspectRatio) }   // (empty until first used)
        }
        session.commitConfiguration()
        device = dev
        lensKeyNow = l.key
        rotation = AVCaptureDevice.RotationCoordinator(device: dev, previewLayer: nil)
        // the frame's turn in the portrait viewfinder: 90 degrees for the back cameras, none for the Center Stage
        // camera (upright with the phone upright)
        var upright = dev.position == .front && dev.deviceType == .builtInUltraWideCamera ? 0 : 90
        if #available(iOS 27.0, *), let r = rotation {
            upright = Int(r.videoRotationAngleRelative(toDeviceOrientation: .portrait).rounded()) % 360
        }
        previewRotationNow = upright
        if l.key == "front" { configureSelfie(dev) }
        if let o = subjectObserver { NotificationCenter.default.removeObserver(o) }
        subjectObserver = NotificationCenter.default.addObserver(forName: AVCaptureDevice.subjectAreaDidChangeNotification,
                                                                 object: dev, queue: .main) { [weak self] _ in
            guard let self, !self.locked else { return }
            self.reticle = nil
            self.focus(atUpright: CGPoint(x: 0.5, y: 0.5), lock: false, showReticle: false)
        }
        applyWhiteBalanceNow(dev)

        var photo = photoOutput.maxPhotoDimensions
        if #available(iOS 26.0, *), dev.dynamicAspectRatio != nil { photo = dev.dynamicDimensions }   // Center Stage: its framing
        let flashOK = photoOutput.supportedFlashModes.contains(.on)
        let info = "\(l.name) · \(dev.localizedName) · RAW \(photo.width)×\(photo.height)\(raw ? "" : " · no ProRAW")"
        NSLog("Clicky: %@", info)
        DispatchQueue.main.async {
            self.photoSize = photo
            self.flashAvailable = flashOK
            self.ready = raw
            self.formatInfo = info
            self.switching = false
            self.locked = false
            self.reticle = nil
            self.status = raw ? "" : "ProRAW isn't available on the \(l.name) camera"
        }
    }

    /// On the session queue: the Center Stage camera starts at portrait, normal framing, and its smart-framing monitor
    /// recommends a framing. Apple names the portrait framing "4x3" and landscape "3x4": sizes are given for the phone
    /// held sideways.
    private func configureSelfie(_ d: AVCaptureDevice) {
        recommended = nil
        selfieNow = SelfieFraming()
        if #available(iOS 26.0, *), [AVCaptureDevice.AspectRatio.ratio4x3, .ratio3x4].allSatisfy(d.activeFormat.supportedDynamicAspectRatios.contains),
           let m = d.smartFramingMonitor, d.activeFormat.isSmartFramingSupported, (try? d.lockForConfiguration()) != nil {
            let framings = m.supportedFramings.filter { [.ratio4x3, .ratio3x4].contains($0.aspectRatio) }
            let zooms = framings.map { CGFloat($0.zoomFactor) }
            if let wide = zooms.min(), let normal = zooms.max(), normal > wide * 1.01 {
                selfieZooms = (normal, wide)
                d.setDynamicAspectRatio(.ratio4x3, completionHandler: nil)
                d.videoZoomFactor = normal
                m.enabledFramings = framings
                framing = m.observe(\.recommendedFraming, options: [.new]) { [weak self] m, _ in
                    guard let self, let f = m.recommendedFraming else { return }
                    let pick = SelfieFraming(landscape: f.aspectRatio == .ratio3x4, wide: CGFloat(f.zoomFactor) < normal / 1.01)
                    self.sessionQueue.async {
                        guard pick != self.recommended else { return }     // only changes: a tap holds until then
                        NSLog("Clicky: Center Stage recommends %@, %@", pick.landscape ? "landscape" : "portrait", pick.wide ? "wide" : "normal")
                        self.recommended = pick
                        self.followRecommendation()
                    }
                }
                do { try m.startMonitoring() } catch { NSLog("Clicky: smart framing unavailable: %@", "\(error)") }
            }
            d.unlockForConfiguration()
        }
        let ok = selfieZooms != nil
        DispatchQueue.main.async { self.selfieWide = false; self.selfieLandscape = false; self.centerStage = ok }
    }

    /// On the session queue, before changing camera.
    private func stopFraming() {
        if #available(iOS 26.0, *), framing != nil { device?.smartFramingMonitor?.stopMonitoring() }
        framing = nil
        selfieZooms = nil
    }

    /// On the session queue: a selfie framing (Center Stage).
    private func frameSelfie(_ f: SelfieFraming) {
        guard lensKeyNow == "front", let d = device, let z = selfieZooms, (try? d.lockForConfiguration()) != nil else { return }
        if #available(iOS 26.0, *), f.landscape != selfieNow.landscape {
            d.setDynamicAspectRatio(f.landscape ? .ratio3x4 : .ratio4x3, completionHandler: nil)
        }
        d.ramp(toVideoZoomFactor: f.wide ? z.wide : z.normal, withRate: 4)
        d.unlockForConfiguration()
        selfieNow = f
        DispatchQueue.main.async { self.selfieWide = f.wide; self.selfieLandscape = f.landscape }
    }

    /// On the session queue: with Auto on, the framing Center Stage recommends.
    private func followRecommendation() {
        if autoFraming, let r = recommended { frameSelfie(r) }
    }

    // ------------------------------------------------------------ frames
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer), let dev = device else { return }
        let primaries = CVBufferCopyAttachment(pb, kCVImageBufferColorPrimariesKey, nil) as? String
        let g = dev.deviceWhiteBalanceGains
        let rot = Int((rotation?.videoRotationAngleForHorizonLevelCapture ?? CGFloat(previewRotationNow)).rounded())
        frames.put(pb, FrameMeta(isP3: primaries == (kCVImageBufferColorPrimaries_P3_D65 as String),
                                 gains: SIMD3(g.redGain, g.greenGain, g.blueGain), captureRotation: rot,
                                 previewRotation: previewRotationNow, mirrored: lensKeyNow == "front", lensKey: lensKeyNow))
        if Date().timeIntervalSince(lastKelvinUpdate) > 0.5 {
            lastKelvinUpdate = Date()
            let k = Double(dev.temperatureAndTintValues(for: g).temperature)
            DispatchQueue.main.async { self.currentKelvin = k }
        }
    }

    // ------------------------------------------------------------ controls
    /// Tap: focus and meter at a point (upright viewfinder coordinates 0..1). lock: AE/AF lock there.
    func focus(atUpright p: CGPoint, lock: Bool, showReticle: Bool = true) {
        if showReticle { reticle = p }
        locked = lock
        let poi = frames.get()?.1.framePoint(p) ?? CGPoint(x: p.y, y: 1 - p.x)    // viewfinder -> camera coordinates
        sessionQueue.async {
            guard let d = self.device, (try? d.lockForConfiguration()) != nil else { return }
            defer { d.unlockForConfiguration() }
            if d.isFocusPointOfInterestSupported {
                d.focusPointOfInterest = poi
                d.focusMode = lock ? .autoFocus : (d.isFocusModeSupported(.continuousAutoFocus) ? .continuousAutoFocus : .autoFocus)
            }
            if d.isExposurePointOfInterestSupported {
                d.exposurePointOfInterest = poi
                d.exposureMode = lock && d.isExposureModeSupported(.autoExpose) ? .autoExpose : .continuousAutoExposure
            }
        }
    }

    private func applyWhiteBalance() {
        sessionQueue.async { if let d = self.device { self.applyWhiteBalanceNow(d) } }
    }

    /// On the session queue.
    private func applyWhiteBalanceNow(_ d: AVCaptureDevice) {
        let mode = whiteBalance, k = kelvin, t = tint
        guard (try? d.lockForConfiguration()) != nil else { return }
        defer { d.unlockForConfiguration() }
        if mode == .auto {
            if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }
            return
        }
        guard d.isLockingWhiteBalanceWithCustomDeviceGainsSupported else { return }
        let tt = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: Float(mode.presetKelvin ?? k),
                                                                      tint: Float(mode == .custom ? t : 0))
        var g = d.deviceWhiteBalanceGains(for: tt)
        let mx = d.maxWhiteBalanceGain
        g.redGain = min(max(g.redGain, 1), mx); g.greenGain = min(max(g.greenGain, 1), mx); g.blueGain = min(max(g.blueGain, 1), mx)
        d.setWhiteBalanceModeLocked(with: g, completionHandler: nil)
    }

    var whiteBalanceLabel: String {
        switch whiteBalance {
        case .auto: return currentKelvin > 0 ? "AWB \(Int(currentKelvin.rounded() / 50) * 50)K" : "AWB"
        case .custom: return "\(Int(kelvin))K \(tint >= 0 ? "+" : "")\(Int(tint))"
        default: return whiteBalance.rawValue
        }
    }

    // ------------------------------------------------------------ capture
    func capture() {
        guard ready, !switching, let z = zoom else { return }
        let snapshot = frames.get().flatMap { FrameSnapshot(pixelBuffer: $0.0, rotation: $0.1.captureRotation, mirrored: $0.1.mirrored) }
        let mirror = selfie                                     // a selfie is kept as the viewfinder showed it
        let useFlash = flash && flashAvailable
        let ctx = CaptureContext(date: Date(), ev: lookEV + exposure, whiteBalance: whiteBalanceLabel,
                                 recipe: recipeID, lensKey: selfie ? "front" : z.lens.key,
                                 focal: selfie ? (selfieWide ? "Selfie wide" : "Selfie") : "\(z.mm)mm", crop: photoCrop,
                                 flash: useFlash, frame: snapshot)
        let expected = Int(photoSize.width) * Int(photoSize.height)
        let gps = location.current.map(PhotoMetadata.gps)        // nil: location off for Clicky (iOS Settings)
        capturing += 1
        sessionQueue.async {
            guard let fmt = self.photoOutput.availableRawPhotoPixelFormatTypes.first(where: { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }) else {
                DispatchQueue.main.async { self.capturing -= 1; self.status = "ProRAW not available right now" }
                return
            }
            let s = AVCapturePhotoSettings(rawPixelFormatType: fmt)
            s.maxPhotoDimensions = self.photoOutput.maxPhotoDimensions
            s.photoQualityPrioritization = .quality             // Apple's multi-frame merging (and 48 MP)
            if useFlash, self.photoOutput.supportedFlashModes.contains(.on) { s.flashMode = .on }
            if let c = self.photoOutput.connection(with: .video), let r = self.rotation {
                let a = r.videoRotationAngleForHorizonLevelCapture
                if c.isVideoRotationAngleSupported(a) { c.videoRotationAngle = a }
            }
            let id = s.uniqueID, t0 = Date()
            let del = PhotoCaptureDelegate(gps: gps, willBegin: { resolved in
                let raw = resolved.rawPhotoDimensions
                guard Int(raw.width) * Int(raw.height) < expected else { return }
                let mp = megapixelLabel(Int(raw.width), Int(raw.height))
                DispatchQueue.main.async { self.notice = "iOS delivered \(mp) MP for this shot" }
            }) { data, error in
                DispatchQueue.main.async { self.capturing -= 1 }
                if let data {
                    NSLog("Clicky: %@ RAW after %.2f s, %.1f MB", ctx.focal, Date().timeIntervalSince(t0), Double(data.count) / 1e6)
                    self.onPhoto?(mirror ? RawDecoder.mirrored(dng: data) ?? data : data, ctx)
                }
                if let error {
                    NSLog("Clicky: capture failed: %@", "\(error)")
                    DispatchQueue.main.async { self.status = "Capture failed: \(error.localizedDescription)" }
                }
                self.sessionQueue.async { self.inFlight[id] = nil }
            }
            self.inFlight[id] = del
            self.photoOutput.capturePhoto(with: s, delegate: del)
        }
    }
}
