import ClickyEngine
import MetalKit
import SwiftUI

/// Renders every camera frame through the selected recipe (the same engine as the final image), at screen resolution.
final class ViewfinderRenderer: NSObject, MTKViewDelegate {
    let recipes: RecipeBook
    let camera: CameraController
    let calibration: ViewfinderCalibration
    let ambience: AmbienceModel
    private var cache: CVMetalTextureCache?
    private var targets: LookEngine.PreviewTargets?
    private var linearization: MTLBuffer?
    private var linearizationVersion = -1
    private var linearizationLens = ""
    private var frameIndex: UInt64 = 0
    private var lastDrawn: UInt64 = 0                  // the camera frame on screen
    private let inFlight = DispatchSemaphore(value: 2)
    private(set) var gpuMilliseconds: Double = 0

    init(recipes: RecipeBook, camera: CameraController, calibration: ViewfinderCalibration, ambience: AmbienceModel) {
        self.recipes = recipes; self.camera = camera; self.calibration = calibration; self.ambience = ambience
        super.init()
        CVMetalTextureCacheCreate(nil, nil, recipes.gpu.device, nil, &cache)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    /// Gives back the working textures (made again with the next frame): while Clicky is in the background.
    func release() {
        targets = nil
        linearization = nil
    }

    func draw(in view: MTKView) {
        // Only a new camera frame is drawn (in dim light the camera gives fewer than 30 a second). When iOS says the
        // phone is hot, only every other one at 3/4 size (serious), or every third at half size (critical), so it cools.
        let heat = ProcessInfo.processInfo.thermalState
        let (every, scale): (UInt64, Double) = heat == .critical ? (3, 0.5) : heat == .serious ? (2, 0.75) : (1, 1)
        guard let cache, let engine = recipes.current, let (pb, meta, number) = camera.frames.latest(),
              number &- lastDrawn >= every else { return }
        guard inFlight.wait(timeout: .now()) == .success else { return }      // GPU still busy: skip this refresh
        guard let drawable = view.currentDrawable else { inFlight.signal(); return }
        lastDrawn = number
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        var cv: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm, w, h, 0, &cv)
        guard let cv, let cam = CVMetalTextureGetTexture(cv) else { inFlight.signal(); return }

        // process at display resolution (less when hot), in the frame's own orientation (turned by previewRotation)
        let sideways = meta.previewRotation % 180 != 0
        let across = sideways ? drawable.texture.height : drawable.texture.width
        let down = sideways ? drawable.texture.width : drawable.texture.height
        var pw = min(Int((Double(across) * scale).rounded()), 2016)
        var ph = Int((Double(pw) * Double(h) / Double(w)).rounded())
        if ph > down * 2 { ph = down; pw = Int((Double(ph) * Double(w) / Double(h)).rounded()) }
        if targets?.width != pw || targets?.height != ph { targets = engine.makePreviewTargets(width: pw, height: ph) }
        if linearizationVersion != calibration.version || linearizationLens != meta.lensKey || linearization == nil {
            linearization = calibration.makeBuffer(engine.device, lens: meta.lensKey)
            linearizationVersion = calibration.version
            linearizationLens = meta.lensKey
        }
        guard let targets, let linearization else { inFlight.signal(); return }

        // spatial sizes follow the photo's width: the frame's height when the photo is turned 90 degrees from it, and
        // at 35 / 50 mm only what the frame lines hold
        let turned = meta.captureRotation == 90 || meta.captureRotation == 270
        let photoWidth = Double(turned ? ph : pw) / camera.photoCrop
        let frame = LookEngine.PreviewFrame(ev: camera.lookEV + camera.exposure,
                                            ambience: ambience.matrix(gains: meta.gains, ambience: engine.settings.ambience, lens: meta.lensKey),
                                            orientedWidth: Int(photoWidth.rounded()),
                                            seed: frameIndex &* 0x9E37_79B9_7F4A_7C15, isP3: meta.isP3)
        frameIndex &+= 1
        guard let cmd = engine.queue.makeCommandBuffer() else { inFlight.signal(); return }
        engine.encodePreview(cmd, camera: cam, linearization: linearization, targets: targets, frame: frame)
        engine.encodePresent(cmd, source: targets.output, drawable: drawable.texture, rotation: meta.previewRotation,
                             mirrored: meta.mirrored)
        cmd.present(drawable)
        cmd.addCompletedHandler { [weak self] c in
            _ = cv                                                         // keep the camera texture alive
            self?.gpuMilliseconds = (c.gpuEndTime - c.gpuStartTime) * 1000
            self?.inFlight.signal()
        }
        cmd.commit()
    }
}

struct ViewfinderView: UIViewRepresentable {
    let renderer: ViewfinderRenderer
    var paused = false                    // keeps the last frame: while a photo is open over it, or developing
    let onTap: (CGPoint) -> Void          // normalised upright coordinates
    let onLongPress: (CGPoint) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> MTKView {
        let v = MTKView(frame: .zero, device: renderer.recipes.gpu.device)
        v.framebufferOnly = false
        v.colorPixelFormat = .bgra8Unorm
        (v.layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: CGColorSpace.sRGB)   // our values are sRGB-encoded
        v.preferredFramesPerSecond = 30
        v.isPaused = false
        v.enableSetNeedsDisplay = false
        v.delegate = renderer
        v.backgroundColor = .black
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tap(_:)))
        let hold = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.hold(_:)))
        hold.minimumPressDuration = 0.5
        v.addGestureRecognizer(tap)
        v.addGestureRecognizer(hold)
        return v
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        context.coordinator.parent = self
        if uiView.isPaused != paused { uiView.isPaused = paused }
    }

    final class Coordinator: NSObject {
        var parent: ViewfinderView
        init(_ p: ViewfinderView) { parent = p }
        private func point(_ g: UIGestureRecognizer) -> CGPoint? {
            guard let v = g.view, v.bounds.width > 0, v.bounds.height > 0 else { return nil }
            let p = g.location(in: v)
            return CGPoint(x: p.x / v.bounds.width, y: p.y / v.bounds.height)
        }
        @objc func tap(_ g: UITapGestureRecognizer) { if let p = point(g) { parent.onTap(p) } }
        @objc func hold(_ g: UILongPressGestureRecognizer) { if g.state == .began, let p = point(g) { parent.onLongPress(p) } }
    }
}
