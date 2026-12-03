import ClickyEngine
import Foundation
import UIKit

/// Develops each capture with its recipe, saves it to Photos, and renders it again with other slider values on request
/// (with the same recipe).
final class ShotProcessor {
    let recipes: RecipeBook
    let store: ShotStore
    let calibration: ViewfinderCalibration
    let ambience: AmbienceModel
    private let queue = DispatchQueue(label: "clicky.process", qos: .userInitiated)
    /// The last developed image: full size, or (while a look slider moves) a quick smaller one.
    private var cached: (id: String, image: DevelopedImage, engine: LookEngine, full: Bool)?
    /// The quick develop's longest side (px): enough for the screen.
    static let quickSide = 2048

    init(recipes: RecipeBook, store: ShotStore, calibration: ViewfinderCalibration, ambience: AmbienceModel) {
        self.recipes = recipes; self.store = store; self.calibration = calibration; self.ambience = ambience
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil) { [weak self] _ in
            self?.queue.async { self?.cached = nil }        // the kept developed image is the big one (up to ~0.6 GB at 48 MP)
        }
    }

    /// Drops the kept developed image if it is this shot's (before its files are deleted).
    func forget(_ id: String) { queue.async { if self.cached?.id == id { self.cached = nil } } }

    // ------------------------------------------------------------ in the background
    // iOS lets an app use the GPU only while it's on screen (Background GPU Access isn't open to free Apple IDs), and
    // developing needs the GPU. So in the background, develops and saves wait, and one cut off is done again, when
    // Clicky is back. A RAW is on disk before its develop starts, so if iOS ends the app meanwhile, the next launch
    // develops it.
    private let lock = NSLock()
    private var background = false
    private var waiting = [() -> Void]()           // on the queue: work held until Clicky is back

    var inBackground: Bool { lock.lock(); defer { lock.unlock() }; return background }

    /// Clicky leaves the screen: GPU work waits, and the kept developed image's memory goes back.
    func enterBackground() {
        lock.lock(); background = true; lock.unlock()
        queue.async { self.cached = nil; self.recipes.gpu.ciContext.clearCaches() }
    }

    /// Back on screen: the work held meanwhile, in order.
    func enterForeground() {
        lock.lock(); background = false; lock.unlock()
        queue.async {
            let held = self.waiting
            self.waiting.removeAll()
            if !held.isEmpty { NSLog("Clicky: back on screen, %d held", held.count) }
            held.forEach { $0() }
        }
    }

    /// On the queue: in the background, `work` waits for Clicky to come back (true).
    private func hold(_ work: @escaping () -> Void) -> Bool {
        guard inBackground else { return false }
        waiting.append(work)
        return true
    }

    /// `done` on the main queue once the work queued so far has run, or is held.
    func whenSettled(_ done: @escaping () -> Void) { queue.async { DispatchQueue.main.async(execute: done) } }

    /// After capture: save the DNG (right away, so queued shots don't sit in memory), then develop, grain, JPEG,
    /// Photos, and learn the viewfinder calibration. `done` on the main queue.
    func process(dng: Data, context ctx: CaptureContext, existingID: String? = nil, done: @escaping (Shot?, UIImage?, String?) -> Void) {
        let id = existingID ?? ShotStore.newID(ctx.date)
        let url = store.dngURL(id)
        let seed = LookEngine.grainSeed(of: dng)
        if existingID == nil {
            do { try dng.write(to: url, options: .atomic) } catch {
                DispatchQueue.main.async { done(nil, nil, "Couldn't save the RAW: \(error.localizedDescription)") }
                return
            }
        }
        queue.async { self.develop(id: id, url: url, seed: seed, context: ctx, done: done) }
    }

    /// On the queue: a saved RAW developed with the recipe, its JPEG, Photos, and the viewfinder calibration.
    private func develop(id: String, url: URL, seed: UInt64, context ctx: CaptureContext, done: @escaping (Shot?, UIImage?, String?) -> Void) {
        let again = { self.develop(id: id, url: url, seed: seed, context: ctx, done: done) }
        if hold(again) { return }
        do {
            let t0 = Date()
            self.cached = nil                                    // memory: one developed image at a time
            let engine = try self.recipes.engine(ctx.recipe)
            engine.resetTimings()
            let (dev, info) = try engine.developRAW(url: url, ev: ctx.ev, seed: seed, crop: ctx.crop)
            self.cached = (id, dev, engine, true)
            let t1 = Date()
            let (jpeg, thumb) = try self.encode(dev, [:], engine, metadataFrom: url)
            try? thumb?.jpegData(compressionQuality: 0.8)?.write(to: self.store.thumbURL(id))
            try? jpeg.write(to: self.store.jpegURL(id), options: .atomic)
            var shot = Shot(id: id, date: ctx.date, ev: ctx.ev, whiteBalance: ctx.whiteBalance, values: nil,
                            width: dev.width, height: dev.height, photosID: nil, seed: seed, lens: ctx.focal, flash: ctx.flash,
                            crop: ctx.crop > 1 ? ctx.crop : nil, recipe: ctx.recipe)
            self.store.save(shot)
            let gpu = engine.timings.sorted { $0.value > $1.value }.map { String(format: "%@ %.0f", $0.key, $0.value) }.joined(separator: ", ")
            let location = PhotoMetadata.location(of: url)
            NSLog("Clicky: %@ %@ %@ %dx%d: develop %.2f s, grain + JPEG %.2f s (GPU ms: %@)%@", id, engine.recipe.name, ctx.focal,
                  dev.width, dev.height, t1.timeIntervalSince(t0), Date().timeIntervalSince(t1), gpu,
                  location == nil ? " · no location" : " · located")
            PhotoLibrary.add(jpeg: jpeg, date: ctx.date, location: location) { localID, error in
                self.queue.async {
                    shot.photosID = localID
                    self.store.save(shot)
                    DispatchQueue.main.async { done(shot, thumb, error.map { "Not saved to Photos: \($0.localizedDescription)" }) }
                }
            }
            self.ambience.learn(info, lens: ctx.lensKey)
            if let frame = ctx.frame, !ctx.flash, !self.inBackground {  // (a flash shot isn't lit like the frame before it)
                self.calibration.learn(from: frame, raw: url, info: info, headroomEV: LookEngine.rawHeadroomEV,
                                       context: engine.ciContext, lens: ctx.lensKey)
                let g = self.calibration.gainsEV(ctx.lensKey)
                NSLog("Clicky: viewfinder calibration %@: %d shots, last error %.2f EV, spread %.2f EV, gains %+.2f %+.2f %+.2f EV",
                      ctx.lensKey, self.calibration.shots(ctx.lensKey), self.calibration.lastErrorEV(ctx.lensKey) ?? .nan,
                      self.calibration.lastSpreadEV(ctx.lensKey) ?? .nan, g.x, g.y, g.z)
            }
        } catch {
            if hold(again) { NSLog("Clicky: %@ develops when Clicky is back on screen", id); return }   // cut off by the background
            NSLog("Clicky: processing failed: %@", "\(error)")
            DispatchQueue.main.async { done(nil, nil, "Couldn't develop the photo: \(error)") }
        }
    }

    /// A shot's slider values: those it stores, the recipe's defaults for the rest.
    static func values(_ shot: Shot, _ engine: LookEngine) -> SliderValues {
        engine.defaults.merging(shot.values ?? [:]) { $1 }
    }

    /// The shot developed with its own recipe and these sliders (kept until another develop). Full size, or a quick
    /// smaller one when the look changed and `full` is false. Without the RAW: its JPEG, with the grain it was made
    /// with taken out (look sliders can't change then).
    private func developed(_ shot: Shot, values: SliderValues, full: Bool) throws -> (DevelopedImage, LookEngine, Bool) {
        let engine = try recipes.engine(shot.recipe)
        let raw = store.hasRAW(shot.id)
        if let c = cached, c.id == shot.id, c.engine === engine, c.full || !full,
           !raw || engine.sameLook(c.image.sliders, engine.sliderVector(values)) {
            return (c.image, engine, c.full)
        }
        cached = nil                                    // free the previous one first (memory)
        let dev = raw
            ? try engine.developRAW(url: store.dngURL(shot.id), ev: shot.ev, seed: shot.seed, crop: shot.crop ?? 1, values: values,
                                    maxSide: full ? nil : Self.quickSide).0
            : try engine.developJPEG(url: store.grainSource(shot.id), seed: shot.seed,
                                     made: engine.defaults.merging(shot.sourceValues ?? shot.values ?? [:]) { $1 })
        let isFull = full || !raw
        cached = (shot.id, dev, engine, isFull)
        return (dev, engine, isFull)
    }

    /// The JPEG (with the camera's metadata and location from `source`, the DNG or an earlier JPEG) and a thumbnail.
    private func encode(_ dev: DevelopedImage, _ values: SliderValues, _ engine: LookEngine, metadataFrom source: URL) throws -> (Data, UIImage?) {
        let px = try engine.pixels(dev, values)
        let jpeg = PhotoMetadata.jpeg(JPEGEncoder.encode(rgba: px, width: dev.width, height: dev.height), adding: PhotoMetadata.metadata(of: source))
        return (jpeg, Self.image(px, dev.width, dev.height, maxSide: 600))
    }

    /// The shot rendered with these slider values, for the review screen: the saved JPEG when they are the shot's own,
    /// else a new render, quick and smaller while the look changes unless `full`. `done(image, fullSize)` on main.
    func preview(_ shot: Shot, values: SliderValues, full: Bool, done: @escaping (UIImage?, Bool) -> Void) {
        queue.async {
            guard let engine = try? self.recipes.engine(shot.recipe) else { DispatchQueue.main.async { done(nil, true) }; return }
            if engine.sliderVector(values) == engine.sliderVector(Self.values(shot, engine)),
               let img = UIImage(contentsOfFile: self.store.jpegURL(shot.id).path) {
                DispatchQueue.main.async { done(img, true) }       // the saved render: no develop needed
                return
            }
            guard !self.inBackground, let (dev, engine, isFull) = try? self.developed(shot, values: values, full: full) else {
                DispatchQueue.main.async { done(nil, true) }; return
            }
            guard let px = try? engine.pixels(dev, values) else { DispatchQueue.main.async { done(nil, true) }; return }
            let img = Self.image(px, dev.width, dev.height, maxSide: nil)
            DispatchQueue.main.async { done(img, isFull) }
        }
    }

    /// Saves new slider values: renders at full size, and replaces the photo in Photos (as an edit, so Photos can
    /// revert it).
    func save(_ shot: Shot, values: SliderValues, done: @escaping (Shot, String?) -> Void) {
        queue.async { self.saveNow(shot, values: values, done: done) }
    }

    /// On the queue (held in the background, like a develop).
    private func saveNow(_ shot: Shot, values: SliderValues, done: @escaping (Shot, String?) -> Void) {
        let again = { self.saveNow(shot, values: values, done: done) }
        if hold(again) { return }
        do {
            let (dev, engine, _) = try self.developed(shot, values: values, full: true)
            let source = self.store.hasRAW(shot.id) ? self.store.dngURL(shot.id) : self.store.grainSource(shot.id)
            let (jpeg, thumb) = try self.encode(dev, values, engine, metadataFrom: source)
            let location = PhotoMetadata.location(of: source)
            var s = shot
            if !self.store.hasRAW(s.id), s.sourceValues == nil { s.sourceValues = Self.values(shot, engine) }  // its JPEG: the source
            s.values = values
            try? thumb?.jpegData(compressionQuality: 0.8)?.write(to: self.store.thumbURL(s.id))
            self.store.keepGrainSource(s.id)
            try? jpeg.write(to: self.store.jpegURL(s.id), options: .atomic)
            let finish: (String?, String?) -> Void = { localID, message in
                self.queue.async {
                    if let localID { s.photosID = localID }
                    self.store.save(s)
                    DispatchQueue.main.async { done(s, message) }
                }
            }
            let adjustment = (try? JSONEncoder().encode(values)) ?? Data()
            if let id = shot.photosID {
                PhotoLibrary.replace(localID: id, jpeg: jpeg, adjustment: adjustment) { ok, _ in
                    if ok { finish(nil, nil) }
                    else { PhotoLibrary.add(jpeg: jpeg, date: shot.date, location: location) { newID, e in finish(newID, e.map { "Not saved: \($0.localizedDescription)" } ?? "Saved as a new photo") } }
                }
            } else {
                PhotoLibrary.add(jpeg: jpeg, date: shot.date, location: location) { newID, e in finish(newID, e.map { "Not saved: \($0.localizedDescription)" }) }
            }
        } catch {
            if hold(again) { return }
            DispatchQueue.main.async { done(shot, "Couldn't open the photo") }
        }
    }

    static func image(_ px: [UInt8], _ w: Int, _ h: Int, maxSide: Int?) -> UIImage? {
        var px = px, w = w, h = h
        if let m = maxSide, max(w, h) > m {                       // box downscale by an integer factor, then exact size
            let f = Int((Double(max(w, h)) / Double(m)).rounded(.up))
            let sw = w / f, sh = h / f
            var small = [UInt8](repeating: 255, count: sw * sh * 4)
            px.withUnsafeBufferPointer { src in
                small.withUnsafeMutableBufferPointer { dst in
                    DispatchQueue.concurrentPerform(iterations: sh) { y in
                        for x in 0..<sw {
                            var r = 0, g = 0, b = 0
                            for yy in 0..<f { for xx in 0..<f {
                                let o = ((y * f + yy) * w + x * f + xx) * 4
                                r += Int(src[o]); g += Int(src[o + 1]); b += Int(src[o + 2])
                            } }
                            let n = f * f, o = (y * sw + x) * 4
                            dst[o] = UInt8(r / n); dst[o + 1] = UInt8(g / n); dst[o + 2] = UInt8(b / n)
                        }
                    }
                }
            }
            px = small; w = sw; h = sh
        }
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let provider = CGDataProvider(data: Data(px) as CFData),
              let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: cs,
                               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider,
                               decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
