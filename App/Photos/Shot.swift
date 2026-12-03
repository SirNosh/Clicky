import ClickyEngine
import Foundation
import UIKit

/// One photo: its ProRAW (kept in the app for a while, so it can be adjusted again) and how it was rendered.
struct Shot: Codable, Identifiable, Hashable {
    var id: String
    var date: Date
    var ev: Double                      // the ev it was developed with (the recipe's + the dial)
    var whiteBalance: String
    var values: SliderValues?           // its recipe's sliders, by name (nil: the defaults)
    var width: Int
    var height: Int
    var photosID: String?               // the asset in Photos
    var seed: UInt64
    var lens: String?                   // focal length, "35mm" (earlier shots: "1×")
    var flash: Bool?
    var crop: Double?                   // 35 / 50 mm: the centre 1/crop of the main camera's frame
    var sourceValues: SliderValues?     // without the RAW: the sliders the kept source JPEG was made with
    var recipe: String?                 // the recipe's id (nil: taken before recipes, with the built-in one)
}

/// The shots' files in Documents/Shots (shown in Files and in Finder): for each, its RAW (for a while), the JPEG as
/// in Photos, a thumbnail and its record.
final class ShotStore {
    let dir: URL

    init() {
        dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Shots", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    static func newID(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss-SSS"
        f.locale = Locale(identifier: "en_US_POSIX")
        return "Clicky-" + f.string(from: date)
    }

    func dngURL(_ id: String) -> URL { dir.appendingPathComponent(id + ".dng") }
    func thumbURL(_ id: String) -> URL { dir.appendingPathComponent(id + ".thumb.jpg") }
    /// The rendered JPEG (the same bytes as in Photos), so the review screen can show it without developing again.
    func jpegURL(_ id: String) -> URL { dir.appendingPathComponent(id + ".jpg") }
    func recordURL(_ id: String) -> URL { dir.appendingPathComponent(id + ".json") }

    func save(_ s: Shot) {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? enc.encode(s).write(to: recordURL(s.id), options: .atomic)
    }

    func all() -> [Shot] {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }
            .compactMap { try? dec.decode(Shot.self, from: Data(contentsOf: $0)) }
            .sorted { $0.date > $1.date }
    }

    func thumbnail(_ id: String) -> UIImage? { UIImage(contentsOfFile: thumbURL(id).path) }

    /// RAWs saved without a record (their develop failed or the app was stopped): (id, file date).
    func undeveloped() -> [(String, Date)] {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.creationDateKey])) ?? []
        return files.filter { $0.pathExtension == "dng" }
            .map { $0.deletingPathExtension().lastPathComponent }
            .filter { !FileManager.default.fileExists(atPath: recordURL($0).path) }
            .map { id in (id, (try? dngURL(id).resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()) }
    }

    /// Removes a shot's files, the RAW first (a RAW without its record would be developed again at launch).
    func delete(_ id: String) {
        for u in [dngURL(id), thumbURL(id), recordURL(id), jpegURL(id), sourceURL(id)] { try? FileManager.default.removeItem(at: u) }
    }

    /// Deletes the RAW only: the shot stays, with its JPEG.
    func deleteRAW(_ id: String) { try? FileManager.default.removeItem(at: dngURL(id)) }

    func hasJPEG(_ id: String) -> Bool { FileManager.default.fileExists(atPath: jpegURL(id).path) }
    func rawBytes(_ id: String) -> Int64 { Self.size(dngURL(id)) }

    /// Once the RAW is gone, new grain starts from the JPEG the RAW made (so edits don't build on each other): that's
    /// the JPEG copy itself, or, after a first such edit, the copy it was moved to.
    func sourceURL(_ id: String) -> URL { dir.appendingPathComponent(id + ".source.jpg") }
    func grainSource(_ id: String) -> URL {
        FileManager.default.fileExists(atPath: sourceURL(id).path) ? sourceURL(id) : jpegURL(id)
    }

    /// Before a RAW-less shot's JPEG copy is replaced by a new rendering, keep the RAW-made one as the source.
    func keepGrainSource(_ id: String) {
        guard !hasRAW(id), !FileManager.default.fileExists(atPath: sourceURL(id).path) else { return }
        try? FileManager.default.moveItem(at: jpegURL(id), to: sourceURL(id))
    }

    func hasRAW(_ id: String) -> Bool { FileManager.default.fileExists(atPath: dngURL(id).path) }

    /// Bytes a shot takes in Clicky: its RAW, the JPEG copy, thumbnail and record.
    func bytes(_ id: String) -> Int64 {
        [dngURL(id), jpegURL(id), sourceURL(id), thumbURL(id), recordURL(id)].reduce(Int64(0)) { $0 + Self.size($1) }
    }

    /// RAWs kept, and the bytes all shots take.
    func usage() -> (raws: Int, bytes: Int64) {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return (files.filter { $0.pathExtension == "dng" }.count, files.reduce(Int64(0)) { $0 + Self.size($1) })
    }

    private static func size(_ u: URL) -> Int64 { Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
}
