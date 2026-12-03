import ClickyEngine
import ImageIO
import Observation
import Photos
import UIKit
import os

/// Wires the camera, the recipes, the viewfinder and the processor together.
@Observable
final class AppModel {
    /// Days a shot's RAW stays in Clicky. After that the shot keeps only its JPEG: its grain can still be changed, from
    /// the JPEG, less cleanly. Shots that never reached Photos keep their RAW.
    static let keepDays = 7

    let camera = CameraController()
    let store = ShotStore()
    @ObservationIgnored let recipes: RecipeBook?
    @ObservationIgnored let processor: ShotProcessor?
    @ObservationIgnored let renderer: ViewfinderRenderer?
    @ObservationIgnored let calibration: ViewfinderCalibration?
    var engineError: String?
    var shots: [Shot] = []
    var lastThumbnail: UIImage?
    var developing = 0
    var message: String?
    var reviewing: Shot?

    init() {
        NSLog("Clicky: launch · memory available to the app %.2f GB · %@", Double(os_proc_available_memory()) / 1e9,
              ProcessInfo.processInfo.operatingSystemVersionString)
        var book: RecipeBook?
        var err: String?
        do { book = try RecipeBook(gpu: GPU()) } catch { err = "\(error)" }
        recipes = book
        engineError = err ?? (book?.current == nil ? "the recipe doesn't compile" : nil)
        if let book {
            let calibration = ViewfinderCalibration()
            let ambience = AmbienceModel()
            self.calibration = calibration
            processor = ShotProcessor(recipes: book, store: store, calibration: calibration, ambience: ambience)
            renderer = ViewfinderRenderer(recipes: book, camera: camera, calibration: calibration, ambience: ambience)
        } else {
            processor = nil; renderer = nil; calibration = nil
        }
        shots = store.all()
        lastThumbnail = shots.first.flatMap { store.thumbnail($0.id) }
        removeExpired()
        camera.onPhoto = { [weak self] data, ctx in self?.develop(data, ctx) }
        book?.onSelect = { [weak self] e in self?.use(e) }
        if let e = book?.current { use(e) }
        recoverUndeveloped()
    }

    /// New photos are taken with this recipe (its exposure, and its sliders' defaults).
    private func use(_ e: LookEngine) {
        camera.lookEV = e.settings.ev
        camera.recipeID = e.recipe.id
    }

    /// The recipe a photo was taken with, compiled.
    func engine(for shot: Shot) -> LookEngine? { try? recipes?.engine(shot.recipe) }

    // ------------------------------------------------------------ developing
    /// Develops a RAW (a new capture, or one saved but never developed) and adds the shot.
    private func develop(_ data: Data, _ ctx: CaptureContext, existingID: String? = nil) {
        guard let processor else { return }
        DispatchQueue.main.async { self.developing += 1 }
        processor.process(dng: data, context: ctx, existingID: existingID) { shot, thumb, message in
            self.developing -= 1
            if let shot {
                self.shots.removeAll { $0.id == shot.id }
                self.shots.append(shot)
                self.shots.sort { $0.date > $1.date }
                if self.shots.first?.id == shot.id, let thumb { self.lastThumbnail = thumb }
            }
            if let message { self.flash(message) }
        }
    }

    /// RAWs saved but never developed (the app was stopped meanwhile) are developed now, with the selected recipe's
    /// defaults.
    private func recoverUndeveloped() {
        guard let engine = recipes?.current else { return }
        for (id, date) in store.undeveloped() {
            guard let data = try? Data(contentsOf: store.dngURL(id)) else { continue }
            var model = ""          // e.g. "iPhone18,1 back ultra wide camera"
            if let src = CGImageSourceCreateWithData(data as CFData, nil),
               let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
               let dng = props[kCGImagePropertyDNGDictionary] as? [CFString: Any],
               let m = dng[kCGImagePropertyDNGUniqueCameraModel] as? String { model = m }
            let key = model.contains("ultra wide") ? "ultrawide" : model.contains("telephoto") ? "telephoto" : "wide"
            NSLog("Clicky: developing saved RAW %@", id)
            develop(data, CaptureContext(date: date, ev: engine.settings.ev, whiteBalance: "as shot", recipe: engine.recipe.id,
                                         lensKey: key, focal: ""), existingID: id)
        }
    }

    // ------------------------------------------------------------ leaving the screen and coming back
    /// Clicky goes to the background: a photo already taken still arrives and its RAW is saved, then the camera and
    /// location stop. Develops wait for Clicky to come back (iOS gives apps the GPU only on screen), and the big
    /// buffers go, so iOS keeps the app suspended rather than ending it, and it comes back at once.
    func enterBackground() {
        backgrounded = true
        let app = UIApplication.shared
        var task = UIBackgroundTaskIdentifier.invalid
        let end = { if task != .invalid { app.endBackgroundTask(task); task = .invalid } }
        task = app.beginBackgroundTask(withName: "Clicky: photos on their way", expirationHandler: end)
        processor?.enterBackground()
        renderer?.release()
        camera.stop(afterCaptures: 15) { [weak self] in
            guard let processor = self?.processor else { end(); return }
            processor.whenSettled(end)                  // its RAW saved, and Photos saves under way handed over
        }
    }

    /// On screen (again): camera, location, and the develops held meanwhile.
    func enterForeground() {
        if backgrounded { processor?.enterForeground() }
        backgrounded = false
        camera.start()
        removeExpired()
    }
    @ObservationIgnored private var backgrounded = false

    // ------------------------------------------------------------ removing shots
    /// Deletes a shot's RAW; the shot stays, as its JPEG.
    func deleteRAW(_ shot: Shot) { dropRAWs([shot]) }

    /// Deletes a shot completely: from Clicky (RAW, JPEG, thumbnail, record) and its photo from Photos (iOS asks; if
    /// the user declines, nothing is deleted). done(true) once it's gone.
    func delete(_ shot: Shot, done: @escaping (Bool) -> Void) {
        guard let pid = shot.photosID else { remove([shot]); done(true); return }
        PhotoLibrary.delete(localID: pid) { ok, error in
            DispatchQueue.main.async {
                if ok {
                    self.remove([shot])
                } else if (error as? PHPhotosError)?.code != .userCancelled {
                    self.flash("Couldn't delete it from Photos" + (error.map { ": \($0.localizedDescription)" } ?? ""))
                }
                done(ok)
            }
        }
    }

    /// Frees the space: every RAW goes now; the shots stay, with their JPEGs.
    func freeUpSpace() { dropRAWs(shots) }

    /// RAWs older than `keepDays` go; their shots stay, with their JPEGs.
    func removeExpired() {
        let cutoff = Date().addingTimeInterval(-Double(Self.keepDays) * 86_400)
        let old = shots.filter { $0.date < cutoff && $0.photosID != nil && store.hasRAW($0.id) }
        guard !old.isEmpty else { return }
        dropRAWs(old)
        NSLog("Clicky: deleted %d RAWs older than %d days", old.count, Self.keepDays)
    }

    /// Deletes RAWs and keeps the shots with their JPEGs; a shot without a JPEG copy (the very first ones) leaves Clicky.
    private func dropRAWs(_ list: [Shot]) {
        var gone = [Shot]()
        for s in list where store.hasRAW(s.id) {
            if store.hasJPEG(s.id) {
                processor?.forget(s.id)
                store.deleteRAW(s.id)
            } else {
                gone.append(s)
            }
        }
        if !gone.isEmpty { remove(gone) }
    }

    private func remove(_ gone: [Shot]) {
        for s in gone {
            processor?.forget(s.id)
            store.delete(s.id)
        }
        let ids = Set(gone.map(\.id))
        shots.removeAll { ids.contains($0.id) }
        lastThumbnail = shots.first.flatMap { store.thumbnail($0.id) }
    }

    func flash(_ text: String) {
        message = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if self.message == text { self.message = nil } }
    }
}
