import ClickyEngine
import Foundation
import Observation

/// The recipes: NOSH's, built in, and any the user imports. Every recipe used is kept by its content
/// (Application Support/Recipes/<id>.metal), so a photo is always developed with the exact recipe it was taken with,
/// even after a newer file of the same name is imported. Recipes are compiled when first used.
@Observable
final class RecipeBook {
    struct Entry: Identifiable, Hashable, Codable {
        let id: String       // the recipe's content hash
        let name: String     // the file's name + " Recipe"
    }

    /// The recipes to pick from: the built-in one, then the imported ones (one per name, the latest).
    private(set) var entries: [Entry] = []
    /// The recipe the viewfinder shows and new photos are taken with.
    private(set) var selected: Entry
    /// The selected recipe, compiled (nil only while a newly picked recipe compiles).
    private(set) var current: LookEngine? = nil

    @ObservationIgnored let gpu: GPU
    @ObservationIgnored let builtInID: String
    /// Called on the main queue when the selected recipe is ready.
    @ObservationIgnored var onSelect: ((LookEngine) -> Void)? = nil
    @ObservationIgnored private var engines = [String: LookEngine]()
    @ObservationIgnored private var names = [String: String]()          // every recipe ever kept: id -> name
    @ObservationIgnored private let lock = NSLock()
    @ObservationIgnored private let dir: URL
    @ObservationIgnored private let defaults = UserDefaults.standard

    /// Recipes from before a change of the recipe format, and what replaces them: NOSH's Recipe before sliders
    /// (2026-11-17) is the built-in one (the same look).
    private static let formerBuiltIn: Set<String> = ["c72afb2fb1efc1af"]

    init(gpu: GPU) throws {
        self.gpu = gpu
        dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Recipes", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let builtIn = try Self.builtIn()
        builtInID = builtIn.id
        let saved = UserDefaults.standard
        let imported = saved.data(forKey: "recipes").flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
        let all = (imported.contains { $0.name == builtIn.name } ? [] : [Entry(id: builtIn.id, name: builtIn.name)]) + imported
        let selectedID = saved.string(forKey: "selectedRecipe").map { Self.formerBuiltIn.contains($0) ? builtIn.id : $0 }
        selected = all.first { $0.id == selectedID } ?? all[0]
        entries = all
        names = saved.dictionary(forKey: "recipeNames") as? [String: String] ?? [:]
        keep(builtIn)
        current = try? engine(selected.id)
        if current == nil, let first = all.first, first.id == builtIn.id {      // a recipe that no longer compiles
            NSLog("Clicky: %@ doesn't compile any more; using %@", selected.name, first.name)
            selected = first
            current = try? engine(first.id)
        }
    }

    /// The recipe Clicky ships with, from the app bundle: NOSH's Recipe.
    static func builtIn() throws -> Recipe {
        guard let url = Bundle.main.url(forResource: "NOSH's", withExtension: "metal", subdirectory: "Recipes") else {
            throw LookEngineError.missingResource("Recipes/NOSH's.metal")
        }
        return try Recipe(contentsOf: url)
    }

    /// A recipe's name, for any recipe ever kept (a photo's may no longer be in the list).
    func name(_ id: String?) -> String { names[id ?? builtInID] ?? "Recipe" }

    /// The compiled recipe for an id (nil: a photo from before recipes, taken with the built-in one). Compiles on
    /// first use.
    func engine(_ id: String?) throws -> LookEngine {
        let id = id.map { Self.formerBuiltIn.contains($0) ? builtInID : $0 } ?? builtInID
        lock.lock(); defer { lock.unlock() }
        if let e = engines[id] { return e }
        let source = try String(contentsOf: url(id), encoding: .utf8)
        let e = try LookEngine(recipe: Recipe(name: name(id), source: source), gpu: gpu)
        e.log = { NSLog("Clicky: %@", $0) }
        engines[id] = e
        return e
    }

    /// Picks a recipe for the viewfinder and new photos; compiles it first if needed.
    func select(_ entry: Entry) {
        guard entry != selected else { return }
        selected = entry
        defaults.set(entry.id, forKey: "selectedRecipe")
        DispatchQueue.global(qos: .userInitiated).async {
            let e = try? self.engine(entry.id)
            DispatchQueue.main.async {
                guard self.selected == entry, let e else { return }
                self.current = e
                self.onSelect?(e)
            }
        }
    }

    /// Imports a recipe file: it must compile. It replaces a recipe of the same name in the list, and is selected.
    /// Call off the main queue (compiling takes a moment).
    func importRecipe(from url: URL) throws -> Entry {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let recipe = try Recipe(contentsOf: url)
        let e = try LookEngine(recipe: recipe, gpu: gpu)
        e.log = { NSLog("Clicky: %@", $0) }
        lock.lock(); engines[recipe.id] = e; lock.unlock()
        keep(recipe)
        let entry = Entry(id: recipe.id, name: recipe.name)
        DispatchQueue.main.sync {
            entries.removeAll { $0.name == entry.name }
            entries.append(entry)
            defaults.set(try? JSONEncoder().encode(entries.filter { $0.id != builtInID }), forKey: "recipes")
            selected = entry
            defaults.set(entry.id, forKey: "selectedRecipe")
            current = e
            onSelect?(e)
        }
        return entry
    }

    private func url(_ id: String) -> URL { dir.appendingPathComponent(id + ".metal") }

    /// Keeps a copy of a recipe for good (photos taken with it may need it again).
    private func keep(_ recipe: Recipe) {
        if !FileManager.default.fileExists(atPath: url(recipe.id).path) {
            try? recipe.source.write(to: url(recipe.id), atomically: true, encoding: .utf8)
        }
        if names[recipe.id] == nil {
            names[recipe.id] = recipe.name
            defaults.set(names, forKey: "recipeNames")
        }
    }
}
