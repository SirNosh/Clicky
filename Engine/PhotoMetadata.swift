import CoreLocation
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// What a finished JPEG says about how it was taken: the camera's EXIF (exposure, ISO, lens, the time), its make and
/// model, and where (GPS), copied from the DNG. Clicky's JPEG writer stores pixels only; this adds the metadata without
/// encoding the JPEG again.
public enum PhotoMetadata {
    /// A file's metadata, for its JPEG: what says how and where it was taken, as stored (exact fractions); not what
    /// describes the RAW's pixels (orientation, size, colour, the DNG's own tags). The JPEG is upright sRGB.
    public static func metadata(of url: URL) -> CGImageMetadata? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let all = CGImageSourceCopyMetadataAtIndex(src, 0, nil) else { return nil }
        let out = CGImageMetadataCreateMutable()
        let skip: Set<String> = ["exif:PixelXDimension", "exif:PixelYDimension", "exif:SubjectArea", "exif:ColorSpace",
                                 "xmp:CreatorTool"]
        let tiff: Set<String> = ["tiff:Make", "tiff:Model", "tiff:DateTime"]
        CGImageMetadataEnumerateTagsUsingBlock(all, nil, nil) { path, tag in
            let p = path as String, ns = p.split(separator: ":").first.map(String.init) ?? ""
            if (["exif", "exifEX", "aux", "photoshop", "xmp"].contains(ns) && !skip.contains(p)) || tiff.contains(p) {
                CGImageMetadataSetTagWithPath(out, nil, path, tag)
            }
            return true
        }
        CGImageMetadataSetValueMatchingImageProperty(out, kCGImagePropertyExifDictionary, kCGImagePropertyExifColorSpace, 1 as CFNumber)
        CGImageMetadataSetValueMatchingImageProperty(out, kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFSoftware, "Clicky" as CFString)
        return out
    }

    /// The JPEG with this metadata added (merged with its own), its pixels and ICC profile untouched. The JPEG itself
    /// if it can't be written.
    public static func jpeg(_ data: Data, adding meta: CGImageMetadata?) -> Data {
        guard let meta, let src = CGImageSourceCreateWithData(data as CFData, nil) else { return data }
        let out = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return data }
        let options: [CFString: Any] = [kCGImageDestinationMetadata: meta, kCGImageDestinationMergeMetadata: true]
        return CGImageDestinationCopyImageSource(dst, src, options as CFDictionary, nil) ? out as Data : data
    }

    /// GPS properties for where a photo is taken (for the DNG, as the camera writes it).
    public static func gps(_ l: CLLocation) -> [String: Any] {
        let utc = TimeZone(identifier: "UTC")!
        let time = DateFormatter(), day = DateFormatter()
        for (f, format) in [(time, "HH:mm:ss.SS"), (day, "yyyy:MM:dd")] {
            f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = utc; f.dateFormat = format
        }
        var g: [CFString: Any] = [
            kCGImagePropertyGPSLatitude: abs(l.coordinate.latitude), kCGImagePropertyGPSLatitudeRef: l.coordinate.latitude >= 0 ? "N" : "S",
            kCGImagePropertyGPSLongitude: abs(l.coordinate.longitude), kCGImagePropertyGPSLongitudeRef: l.coordinate.longitude >= 0 ? "E" : "W",
            kCGImagePropertyGPSTimeStamp: time.string(from: l.timestamp), kCGImagePropertyGPSDateStamp: day.string(from: l.timestamp),
            kCGImagePropertyGPSHPositioningError: l.horizontalAccuracy,
        ]
        if l.verticalAccuracy > 0 {
            g[kCGImagePropertyGPSAltitude] = abs(l.altitude)
            g[kCGImagePropertyGPSAltitudeRef] = l.altitude < 0 ? 1 : 0
        }
        if l.speed >= 0 {
            g[kCGImagePropertyGPSSpeed] = l.speed * 3.6
            g[kCGImagePropertyGPSSpeedRef] = "K"
        }
        return Dictionary(uniqueKeysWithValues: g.map { ($0.key as String, $0.value) })
    }

    /// Where a file says it was taken, if it does.
    public static func location(of url: URL) -> CLLocation? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let g = props[kCGImagePropertyGPSDictionary] as? [CFString: Any],
              let lat = (g[kCGImagePropertyGPSLatitude] as? NSNumber)?.doubleValue,
              let lon = (g[kCGImagePropertyGPSLongitude] as? NSNumber)?.doubleValue else { return nil }
        let sLat = (g[kCGImagePropertyGPSLatitudeRef] as? String) == "S" ? -1.0 : 1.0
        let sLon = (g[kCGImagePropertyGPSLongitudeRef] as? String) == "W" ? -1.0 : 1.0
        let alt = (g[kCGImagePropertyGPSAltitude] as? NSNumber)?.doubleValue
        let below = (g[kCGImagePropertyGPSAltitudeRef] as? NSNumber)?.intValue == 1
        return CLLocation(coordinate: CLLocationCoordinate2D(latitude: sLat * lat, longitude: sLon * lon),
                          altitude: alt.map { below ? -$0 : $0 } ?? 0,
                          horizontalAccuracy: (g[kCGImagePropertyGPSHPositioningError] as? NSNumber)?.doubleValue ?? 0,
                          verticalAccuracy: alt == nil ? -1 : 0, timestamp: Date())
    }
}
