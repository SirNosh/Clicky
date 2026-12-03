import SwiftUI
import UniformTypeIdentifiers

/// Where Clicky's source and the recipe guide (RECIPES.md) live.
enum AppLinks {
    static let repository = URL(string: "https://github.com/SirNosh/Clicky")!
}

/// The recipes to shoot with, and Import Recipe (a recipe file from Files: it must compile).
struct RecipeSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @AppStorage("importNoticeShown") private var importNoticeShown = false
    @State private var showNotice = false
    @State private var showImporter = false
    @State private var importing = false
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            List {
                if let book = model.recipes {
                    Section {
                        ForEach(book.entries) { e in
                            Button { book.select(e); dismiss() } label: {
                                HStack {
                                    Text(e.name)
                                    Spacer()
                                    if e == book.selected { Image(systemName: "checkmark").foregroundStyle(.yellow) }
                                }
                            }
                            .foregroundStyle(.primary)
                        }
                    }
                }
                Section {
                    Button {
                        if importNoticeShown { showImporter = true } else { showNotice = true }
                    } label: {
                        HStack {
                            Label("Import Recipe", systemImage: "square.and.arrow.down")
                            Spacer()
                            if importing { ProgressView() }
                        }
                    }
                    .disabled(importing || model.recipes == nil)
                }
            }
            .navigationTitle("Recipes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .alert("Make your own recipe", isPresented: $showNotice) {
            Button("Open GitHub") { importNoticeShown = true; openURL(AppLinks.repository) }
            Button("Continue") { importNoticeShown = true; showImporter = true }
        } message: {
            Text("Clicky is open source, and its recipes are scripts you can change or write yourself. "
                 + "To make your own, follow the steps on GitHub.")
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.item]) { result in
            guard case .success(let url) = result, let book = model.recipes else { return }
            importing = true
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    _ = try book.importRecipe(from: url)
                    DispatchQueue.main.async { importing = false; dismiss() }
                } catch {
                    DispatchQueue.main.async { importing = false; problem = "\(error)" }
                }
            }
        }
        .alert("This recipe doesn't compile", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK") { problem = nil }
        } message: {
            Text(problem ?? "")
        }
    }
}
