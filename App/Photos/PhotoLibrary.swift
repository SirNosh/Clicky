import CoreLocation
import Foundation
import Photos

/// Saving to, replacing in and deleting from the photo library.
enum PhotoLibrary {
    static func add(jpeg: Data, date: Date, location: CLLocation? = nil, done: @escaping (String?, Error?) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                done(nil, NSError(domain: "Clicky", code: 2, userInfo: [NSLocalizedDescriptionKey: "Photos access is off"]))
                return
            }
            var localID: String?
            PHPhotoLibrary.shared().performChanges({
                let r = PHAssetCreationRequest.forAsset()
                r.creationDate = date
                r.location = location                  // nil: untagged (location off for Clicky)
                r.addResource(with: .photo, data: jpeg, options: nil)
                localID = r.placeholderForCreatedAsset?.localIdentifier
            }) { ok, error in done(ok ? localID : nil, error) }
        }
    }

    /// Deletes a photo from Photos; iOS asks the user to confirm. ok: deleted, or already gone.
    static func delete(localID: String, done: @escaping (Bool, Error?) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
            guard status == .authorized || status == .limited else {
                done(false, NSError(domain: "Clicky", code: 2, userInfo: [NSLocalizedDescriptionKey: "Photos access is off"]))
                return
            }
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: [localID], options: nil)
            guard assets.count > 0 else { done(true, nil); return }
            PHPhotoLibrary.shared().performChanges({ PHAssetChangeRequest.deleteAssets(assets) }) { ok, error in done(ok, error) }
        }
    }

    /// Replaces an asset's rendered image as a Photos edit (needs read-write access; Photos keeps the original).
    static func replace(localID: String, jpeg: Data, adjustment: Data, done: @escaping (Bool, Error?) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
            guard status == .authorized || status == .limited,
                  let asset = PHAsset.fetchAssets(withLocalIdentifiers: [localID], options: nil).firstObject else {
                done(false, nil); return
            }
            let opts = PHContentEditingInputRequestOptions()
            opts.isNetworkAccessAllowed = false
            asset.requestContentEditingInput(with: opts) { input, _ in
                guard let input else { done(false, nil); return }
                let output = PHContentEditingOutput(contentEditingInput: input)
                output.adjustmentData = PHAdjustmentData(formatIdentifier: (Bundle.main.bundleIdentifier ?? "clicky") + ".sliders", formatVersion: "2", data: adjustment)
                do { try jpeg.write(to: output.renderedContentURL) } catch { done(false, error); return }
                PHPhotoLibrary.shared().performChanges({
                    PHAssetChangeRequest(for: asset).contentEditingOutput = output
                }) { ok, error in done(ok, error) }
            }
        }
    }
}
