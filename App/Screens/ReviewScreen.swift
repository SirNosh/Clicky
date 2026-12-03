import ClickyEngine
import SwiftUI

/// A photo after the shot: its recipe's sliders, Save (to Photos, as an edit), share and delete; swipe for the others.
struct ReviewScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var shot: Shot
    @State private var values: SliderValues = [:]   // the sliders as set now (the recipe's names)
    @State private var drafts: [String: SliderValues] = [:]   // unsaved slider changes of photos swiped away from
    @State private var image: UIImage?
    @State private var rendering = false
    @State private var saving = false
    @State private var pending: DispatchWorkItem?
    @State private var full = true                  // the image shown is full size (not the quick look after a change)
    @State private var note: String?
    @State private var askDelete = false
    @State private var askFreeUp = false
    @State private var usage: (raws: Int, bytes: Int64) = (0, 0)

    init(initial: Shot) {
        _shot = State(initialValue: initial)
    }

    /// The photo's recipe: its sliders are this screen's.
    private var recipe: LookEngine? { model.engine(for: shot) }
    private var hasRAW: Bool { model.store.hasRAW(shot.id) }
    /// The values the photo was last saved with.
    private var saved: SliderValues { recipe.map { ShotProcessor.values(shot, $0) } ?? [:] }
    private var changed: Bool { recipe.map { $0.sliderVector(values) != $0.sliderVector(saved) } ?? false }
    private var atDefaults: Bool { recipe.map { $0.sliderVector(values) == $0.sliderVector($0.defaults) } ?? true }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 20) {
                Button("Done") { dismiss() }
                Spacer()
                Text(shot.date, style: .time).font(.footnote).foregroundStyle(.secondary)
                Spacer()
                shareMenu
                Button { askDelete = true } label: { Image(systemName: "trash") }
                    .accessibilityLabel("Delete")
                Button(saving ? "Saving…" : "Save") { save() }.disabled(!changed || saving).opacity(changed && !saving ? 1 : 0.35)
            }
            .padding(.horizontal, 16).frame(height: 44)
            .confirmationDialog("Delete", isPresented: $askDelete, titleVisibility: .visible) {
                if model.store.hasRAW(shot.id) {
                    Button("Delete RAW", role: .destructive) { model.deleteRAW(shot); usage = model.store.usage() }
                    Button("Delete RAW + JPEG", role: .destructive) { deleteShot() }
                } else {
                    Button("Delete JPEG", role: .destructive) { deleteShot() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                let raw = model.store.rawBytes(shot.id), all = model.store.bytes(shot.id)
                Text((raw > 0 ? "RAW \(bytesText(raw)) · " : "") + "JPEG \(bytesText(all - raw))")
            }

            ZStack {
                if let image { ZoomableImage(image: image, onSwipe: step, onZoomIn: zoomedIn) } else { Color(white: 0.05) }
                if rendering || image == nil { ProgressView().controlSize(.large) }
                if let note { VStack { Spacer(); Text(note).font(.footnote).padding(8).background(.black.opacity(0.6), in: .rect(cornerRadius: 8)).padding() } }
            }
            .frame(maxHeight: .infinity)

            VStack(spacing: 12) {
                ForEach(recipe?.sliders ?? []) { slider($0) }
                HStack {
                    Button("Reset to recipe") { values = recipe?.defaults ?? [:] }.disabled(atDefaults)
                    Spacer()
                    Text(model.recipes?.name(shot.recipe) ?? "")      // the recipe the photo was taken with
                        .lineLimit(1)
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(16)

            strip
            storageLine
        }
        .background(Color.black.ignoresSafeArea())
        .foregroundStyle(.white)
        .tint(.white)
        .onAppear {
            values = saved
            render(immediately: true)
            usage = model.store.usage()
        }
        .onChange(of: model.shots.count) { usage = model.store.usage() }
        .onChange(of: values) { render() }
    }

    /// One of the recipe's sliders. A look slider needs the RAW (the photo develops again); a grain slider doesn't.
    private func slider(_ s: RecipeSlider) -> some View {
        let enabled = s.grainOnly || hasRAW
        let value = Binding(get: { values[s.name] ?? s.defaultValue }, set: { values[s.name] = $0 })
        return HStack {
            Text(s.label).lineLimit(1).minimumScaleFactor(0.8).frame(width: 84, alignment: .leading)
            Slider(value: value, in: s.min...s.max, step: Self.step(s))
            Text(Self.text(value.wrappedValue, s)).monospacedDigit().frame(width: 56, alignment: .trailing)
        }
        .font(.footnote)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
    }

    /// About 40 steps over the range, on a round number (1, 2, 2.5, 5 x 10^k).
    static func step(_ s: RecipeSlider) -> Double {
        let raw = (s.max - s.min) / 40, p = pow(10, floor(log10(raw)))
        return ([1, 2, 2.5, 5, 10].map { $0 * p }.first { $0 >= raw * 0.999 } ?? raw)
    }

    static func text(_ v: Double, _ s: RecipeSlider) -> String {
        switch s.unit {
        case "%": return "\(Int(v.rounded()))%"
        case "EV": return abs(v) < 0.005 ? "0 EV" : String(format: "%+.1f EV", v)
        default:
            let digits = max(0, -Int(floor(log10(step(s)))))
            return String(format: "%.\(digits)f", v) + (s.unit.isEmpty ? "" : " " + s.unit)
        }
    }

    private var strip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(model.shots.prefix(40)) { s in
                        Button { open(s) } label: {
                            Group {
                                if let t = model.store.thumbnail(s.id) { Image(uiImage: t).resizable().scaledToFill() } else { Color(white: 0.15) }
                            }
                            .frame(width: 48, height: 48)
                            .clipShape(.rect(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(s.id == shot.id ? Color.white : .clear, lineWidth: 2))
                        }
                        .id(s.id)
                    }
                }
                .padding(.horizontal, 16)
            }
            .onChange(of: shot.id) { _, id in withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo(id, anchor: .center) } }
        }
        .frame(height: 64)
        .padding(.bottom, 8)
    }

    /// Share the RAW (to AirDrop it to a Mac, or save it to Files) or the finished JPEG.
    private var shareMenu: some View {
        Menu {
            if model.store.hasRAW(shot.id) {
                ShareLink(item: model.store.dngURL(shot.id)) { Label("Share RAW (DNG)", systemImage: "camera.aperture") }
            }
            if FileManager.default.fileExists(atPath: model.store.jpegURL(shot.id).path) {
                ShareLink(item: model.store.jpegURL(shot.id)) { Label("Share photo (JPEG)", systemImage: "photo") }
            }
        } label: {
            Image(systemName: "square.and.arrow.up")
        }
        .accessibilityLabel("Share")
    }

    /// How much space Clicky's RAWs take, and a way to free it all.
    private var storageLine: some View {
        HStack {
            Text("\(usage.raws) RAW\(usage.raws == 1 ? "" : "s") · \(bytesText(usage.bytes)) · kept \(AppModel.keepDays) days")
                .foregroundStyle(.secondary)
            Spacer()
            Button("Free up space") { askFreeUp = true }
                .disabled(usage.raws == 0 || model.developing > 0)
        }
        .font(.caption)
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
        .confirmationDialog("Free up space?", isPresented: $askFreeUp, titleVisibility: .visible) {
            Button("Delete all \(usage.raws) RAWs now", role: .destructive) {
                model.freeUpSpace()
                usage = model.store.usage()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your photos stay, in Clicky and in Photos. Their grain can still be changed, from the JPEG, less cleanly.")
        }
    }

    private func bytesText(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }

    /// Deletes the current shot (RAW + JPEG, also from Photos), then shows the next one, or closes when none is left.
    private func deleteShot() {
        let gone = shot
        let next = model.shots.firstIndex(where: { $0.id == gone.id }).flatMap { i in
            model.shots.indices.contains(i + 1) ? model.shots[i + 1] : (i > 0 ? model.shots[i - 1] : nil)
        }
        model.delete(gone) { ok in
            guard ok else { return }
            usage = model.store.usage()
            if let next { open(next) } else { dismiss() }
        }
    }

    /// Swipe on the photo: +1 the next one (older, to the right in the strip), -1 the previous; false at either end.
    private func step(_ by: Int) -> Bool {
        guard let i = model.shots.firstIndex(where: { $0.id == shot.id }), model.shots.indices.contains(i + by) else { return false }
        open(model.shots[i + by])
        return true
    }

    /// Shows another photo. Unsaved slider changes stay with their photo until this screen closes.
    private func open(_ s: Shot) {
        guard s.id != shot.id else { return }
        drafts[shot.id] = changed ? values : nil
        shot = s
        values = drafts[s.id] ?? saved
        image = model.store.thumbnail(s.id)          // at once, until the photo itself is ready
        render(immediately: true)
    }

    /// A new render for the sliders: when the look changes, a quick smaller one (sharper than the screen); full size
    /// when zoomed in, or on Save. A 48 MP photo takes seconds and much memory to develop, so not on every change.
    private func render(immediately: Bool = false, fullSize: Bool = false) {
        pending?.cancel()
        let item = DispatchWorkItem {
            guard let p = model.processor else { return }
            rendering = true
            let want = values, id = shot.id
            p.preview(shot, values: want, full: fullSize) { img, isFull in
                guard id == shot.id, want == values else { return }
                rendering = false
                if let img { image = img; full = isFull }
            }
        }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + (immediately ? 0 : 0.15), execute: item)
    }

    /// Zoomed in on a quick look: the photo at full size, to see the grain as it will be.
    private func zoomedIn() {
        if !full, !rendering { render(immediately: true, fullSize: true) }
    }

    private func save() {
        guard let p = model.processor else { return }
        saving = true
        p.save(shot, values: values) { updated, message in
            saving = false
            drafts[updated.id] = nil
            if shot.id == updated.id { shot = updated }         // (unless another photo is showing by now)
            if let i = model.shots.firstIndex(where: { $0.id == updated.id }) { model.shots[i] = updated }
            if model.shots.first?.id == updated.id { model.lastThumbnail = model.store.thumbnail(updated.id) }
            note = message ?? "Saved to Photos"
            if shot.id == updated.id { render(immediately: true) }    // the saved photo, full size
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { note = nil }
        }
    }
}
