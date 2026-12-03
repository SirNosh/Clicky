import CryptoKit
import Foundation

/// A recipe: one Metal source file that defines a look (RECIPES.md). Its name is the file's name + " Recipe"; its id is
/// a hash of the source, so a photo keeps the exact recipe it was taken with.
public struct Recipe: Hashable, Sendable {
    public let name: String
    public let source: String
    public let id: String

    public init(name: String, source: String) {
        self.name = name
        self.source = source
        id = SHA256.hash(data: Data(source.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    public init(contentsOf url: URL) throws {
        self.init(name: Self.name(forFile: url), source: try String(contentsOf: url, encoding: .utf8))
    }

    /// "Sunset.metal" -> "Sunset Recipe".
    public static func name(forFile url: URL) -> String { url.deletingPathExtension().lastPathComponent + " Recipe" }
}

/// What a recipe sets (RECIPES.md), read back from the compiled recipe (kernel recipe_settings, in this order).
public struct RecipeSettings {
    static let count = 11
    public let ev: Double              // default exposure, EV
    public let ambience: Double        // white balance: share of the way from the as-shot white to daylight
    public let detailSmall: Double     // local-contrast blurs, sigma in px at 4000 px wide
    public let detailLarge: Double
    public let glow: Double            // glow blur, sigma as a share of the width
    public let grainFields: Int        // grain noise fields, 0...8 (0: no grain)
    public let grainDetail: [Double]   // local detail for the grain: band-pass blurs and its smoothing (px at 4000 px)
    public let grainMaskBlur: Double   // recipe_grain_mask's smoothing (px at 4000 px); 0: none
    let sliderCount: Int               // SLIDER lines the compiler saw (checked against the ones Clicky reads)

    init(_ v: [Float]) {
        let d = v.map(Double.init)
        ev = d[0]; ambience = d[1]; detailSmall = d[2]; detailLarge = d[3]; glow = d[4]
        grainFields = Int(d[5].rounded()); grainDetail = [d[6], d[7], d[8]]; grainMaskBlur = d[9]
        sliderCount = Int(d[10].rounded())
    }

    /// The local-detail map is made (all three sizes set).
    public var hasGrainDetail: Bool { grainDetail.allSatisfy { $0 > 0 } }
}

/// Slider values by the recipe's names (what a photo stores). Missing ones are the recipe's defaults.
public typealias SliderValues = [String: Double]

/// One of a recipe's sliders (RECIPES.md): an adjustment the review screen offers for each photo, read by the
/// recipe's functions. SLIDER changes the look (the photo develops again from its RAW); GRAIN_SLIDER only the grain.
public struct RecipeSlider: Hashable, Sendable, Identifiable {
    public let name: String            // the recipe's identifier, stored with the photo
    public let label: String
    public let min: Double
    public let max: Double
    public let defaultValue: Double
    public let unit: String
    public let grainOnly: Bool
    public var id: String { name }

    static let limit = 8

    /// The recipe's SLIDER and GRAIN_SLIDER lines, in order (the order the compiler numbers them).
    static func parse(_ source: String) throws -> [RecipeSlider] {
        let line = try! NSRegularExpression(pattern: #"^[ \t]*(GRAIN_)?SLIDER\((.*?)\)[ \t]*(//.*)?$"#, options: [.anchorsMatchLines])
        let args = try! NSRegularExpression(pattern: #"^\s*([A-Za-z_][A-Za-z0-9_]*)\s*,\s*"([^"]*)"\s*,\s*([^,]+?)\s*,\s*([^,]+?)\s*,\s*([^,]+?)\s*(?:,\s*"([^"]*)"\s*)?$"#)
        let text = source as NSString
        var out = [RecipeSlider]()
        for m in line.matches(in: source, range: NSRange(location: 0, length: text.length)) {
            let inner = text.substring(with: m.range(at: 2))
            let whole = text.substring(with: m.range).trimmingCharacters(in: .whitespaces)
            let i = inner as NSString
            guard let a = args.firstMatch(in: inner, range: NSRange(location: 0, length: i.length)) else {
                throw LookEngineError.recipe("Can't read \(whole): write SLIDER(name, \"Label\", min, max, default, \"unit\") (RECIPES.md)")
            }
            func part(_ k: Int) -> String { a.range(at: k).location == NSNotFound ? "" : i.substring(with: a.range(at: k)) }
            func number(_ k: Int) throws -> Double {
                let t = part(k).trimmingCharacters(in: .whitespaces)
                guard let v = Double(t.hasSuffix("f") || t.hasSuffix("F") ? String(t.dropLast()) : t) else {
                    throw LookEngineError.recipe("\(whole): \(t) isn't a number (RECIPES.md)")
                }
                return v
            }
            let s = RecipeSlider(name: part(1), label: part(2), min: try number(3), max: try number(4),
                                 defaultValue: try number(5), unit: part(6), grainOnly: m.range(at: 1).location != NSNotFound)
            guard s.min < s.max, (s.min...s.max).contains(s.defaultValue) else {
                throw LookEngineError.recipe("\(whole): the default must lie between min and max, and min below max")
            }
            guard !out.contains(where: { $0.name == s.name }) else { throw LookEngineError.recipe("Two sliders are called \(s.name)") }
            out.append(s)
        }
        guard out.count <= limit else { throw LookEngineError.recipe("A recipe has at most \(limit) sliders") }
        return out
    }
}
