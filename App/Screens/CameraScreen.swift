import AVKit
import SwiftUI

struct CameraScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var phase
    @State private var panel: Panel = .exposure
    @State private var showInfo = false
    @State private var flashShutter = false
    @State private var showRecipes = false
    @AppStorage("rawNoticeShown") private var rawNoticeShown = false

    enum Panel { case exposure, whiteBalance }

    var body: some View {
        @Bindable var camera = model.camera
        GeometryReader { geo in
            VStack(spacing: 0) {
                topBar
                viewfinder.frame(width: geo.size.width, height: geo.size.width * 4 / 3)
                controls(camera: $camera)
                Spacer(minLength: 0)
                bottomBar
            }
        }
        .background(Color.black.ignoresSafeArea())
        .onAppear { model.camera.start() }
        .onChange(of: phase) { _, p in
            if p == .active { model.enterForeground() } else if p == .background { model.enterBackground() }
        }
        .onCameraCaptureEvent { event in if event.phase == .ended { shoot() } }
        .alert("RAWs are kept for \(AppModel.keepDays) days", isPresented: Binding(get: { !rawNoticeShown }, set: { if !$0 { rawNoticeShown = true } })) {
            Button("OK") { rawNoticeShown = true }
        } message: {
            Text("Clicky keeps each photo's RAW for \(AppModel.keepDays) days, so you can change its grain at full quality. "
                 + "After that only the JPEG stays: you can still change the grain, but the result won't be as clean.")
        }
        .sheet(isPresented: $showRecipes) { RecipeSheet().environment(model).presentationDetents([.medium, .large]) }
        .fullScreenCover(item: Binding(get: { model.reviewing }, set: { model.reviewing = $0 })) { shot in
            ReviewScreen(initial: shot)
        }
    }

    // ------------------------------------------------------------ top
    /// Shots on their way: arriving from the camera, or developing.
    private var busyCount: Int { model.developing + model.camera.capturing }

    private var topBar: some View {
        HStack(spacing: 12) {
            let flashOn = model.camera.flash && model.camera.flashAvailable
            Button { model.camera.flash.toggle() } label: {
                Image(systemName: flashOn ? "bolt.fill" : "bolt.slash.fill")
                    .foregroundStyle(flashOn ? Color.yellow : Color.white.opacity(0.85))
                    .frame(width: 28, height: 28)
            }
            .disabled(!model.camera.flashAvailable)
            .opacity(model.camera.flashAvailable ? 1 : 0.35)
            .accessibilityLabel(flashOn ? "Flash on" : "Flash off")
            Label(model.camera.whiteBalanceLabel, systemImage: "thermometer.medium")
            if model.camera.locked { Text("AE/AF LOCK").foregroundStyle(.yellow) }
            Spacer()
            Button {   // 48 MP (each lens's native size) or 12 MP
                model.camera.resolution = model.camera.resolution == .max ? .standard : .max
            } label: {
                Text(model.camera.photoMegapixels > 0 ? "\(model.camera.photoMegapixels) MP" : "RAW")
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .overlay(Capsule().stroke(.white.opacity(0.5), lineWidth: 1))
            }
            .disabled(model.camera.switching || model.camera.selfie)      // the selfie camera: 12 MP only
            if busyCount > 0 {
                HStack(spacing: 6) { ProgressView().controlSize(.small); Text("\(busyCount)") }
            }
            Button { showInfo.toggle() } label: { Image(systemName: "info.circle") }
        }
        .font(.footnote.weight(.medium))
        .foregroundStyle(.white.opacity(0.85))
        .padding(.horizontal, 16)
        .frame(height: 32)
    }

    // ------------------------------------------------------------ viewfinder
    private var viewfinder: some View {
        ZStack {
            Group {                                         // the photo's frame: 3:4, or 4:3 for a landscape selfie
                if let renderer = model.renderer {
                    // paused while a photo develops: the last frame stays, and the GPU is the develop's
                    ViewfinderView(renderer: renderer, paused: model.reviewing != nil || phase != .active || model.developing > 0,
                                   onTap: { p in model.camera.focus(atUpright: p, lock: false) },
                                   onLongPress: { p in model.camera.focus(atUpright: p, lock: true) })
                } else {
                    Color(white: 0.08)
                }
            }
            .aspectRatio(model.camera.frameAspect, contentMode: .fit)
            .overlay {
                GeometryReader { geo in
                    if let r = model.camera.reticle {
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(model.camera.locked ? Color.yellow : Color.white, lineWidth: 1.5)
                            .frame(width: 72, height: 72)
                            .position(x: r.x * geo.size.width, y: r.y * geo.size.height)
                            .allowsHitTesting(false)
                    }
                }
            }
            frameLines
            if flashShutter { Color.black.opacity(0.6).allowsHitTesting(false) }
            VStack {
                if let text = model.engineError.map({ "Recipe: \($0)" }) ?? (model.camera.status.isEmpty ? nil : model.camera.status) {
                    Text(text).font(.callout).padding(10).background(.black.opacity(0.6), in: .rect(cornerRadius: 8)).padding()
                }
                Spacer()
                if let m = model.message ?? model.camera.notice {
                    Text(m).font(.footnote).padding(8).background(.black.opacity(0.6), in: .rect(cornerRadius: 8)).padding(.bottom, 8)
                        .onAppear {
                            let shown = m
                            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if model.camera.notice == shown { model.camera.notice = nil } }
                        }
                }
                if showInfo { infoPanel }
                zoomPicker.padding(.bottom, 12)
            }
            .foregroundStyle(.white)
        }
        .clipped()
    }

    /// 35 and 50 mm: the main camera's whole view, with frame lines around what the photo will hold.
    @ViewBuilder private var frameLines: some View {
        if let z = model.camera.zoom, !z.native, !model.camera.selfie {
            GeometryReader { geo in
                let w = geo.size.width / z.crop, h = geo.size.height / z.crop
                let frame = CGRect(x: (geo.size.width - w) / 2, y: (geo.size.height - h) / 2, width: w, height: h)
                Path { p in                                     // outside the frame, slightly darker
                    p.addRect(CGRect(origin: .zero, size: geo.size))
                    p.addRoundedRect(in: frame, cornerSize: CGSize(width: 14, height: 14))
                }
                .fill(Color.black.opacity(0.35), style: FillStyle(eoFill: true))
                ZStack {
                    RoundedRectangle(cornerRadius: 14).stroke(.white, lineWidth: 2).frame(width: w, height: h)
                    Text("\(z.mm)mm").font(.system(size: 15, weight: .bold)).offset(y: -h / 2 - 16)
                }
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.5), radius: 2)
                .position(x: frame.midX, y: frame.midY)
            }
            .allowsHitTesting(false)
        }
    }

    /// Focal lengths: each camera's own (with its zoom underneath), and 35 / 50 mm framed on the main camera. Then the
    /// flip to the selfie camera, which has Auto framing, zoom out and rotate (landscape) instead.
    private var zoomPicker: some View {
        let camera = model.camera
        return HStack(spacing: 10) {
            if camera.selfie {
                if camera.centerStage {
                    roundButton(on: camera.selfieAuto, label: camera.selfieAuto ? "Auto framing on" : "Auto framing off") {
                        camera.selfieAuto.toggle()
                    } content: {
                        Text("AUTO").font(.system(size: 11, weight: .bold))
                    }
                    roundButton(on: camera.selfieWide, label: camera.selfieWide ? "Zoom in" : "Zoom out") {
                        camera.toggleSelfieWide()
                    } content: {
                        Image(systemName: camera.selfieWide ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    roundButton(on: camera.selfieLandscape, label: camera.selfieLandscape ? "Portrait" : "Landscape") {
                        camera.toggleSelfieLandscape()
                    } content: {
                        Image(systemName: camera.selfieLandscape ? "rectangle.landscape.rotate" : "rectangle.portrait.rotate")
                            .font(.system(size: 17, weight: .medium))
                    }
                }
            } else {
                ForEach(camera.zooms) { z in
                    roundButton(on: z.id == camera.zoom?.id, label: "\(z.mm) mm") { camera.select(z) } content: {
                        VStack(spacing: -1) {
                            Text("\(z.mm)").font(.system(size: 15, weight: .semibold))
                            if let t = z.times { Text(t).font(.system(size: 9, weight: .bold)) }
                        }
                    }
                }
            }
            if camera.selfieAvailable {
                roundButton(on: false, label: camera.selfie ? "Back camera" : "Selfie camera") { camera.flip() } content: {
                    Image(systemName: "arrow.triangle.2.circlepath.camera").font(.system(size: 17, weight: .medium))
                }
            }
        }
        .disabled(camera.switching)
        .animation(.easeOut(duration: 0.15), value: camera.zoom?.id)
        .animation(.easeOut(duration: 0.15), value: camera.selfie)
    }

    /// A round button over the viewfinder, white when on.
    private func roundButton<Content: View>(on: Bool, label: String, action: @escaping () -> Void,
                                            @ViewBuilder content: () -> Content) -> some View {
        Button(action: action) {
            content()
                .foregroundStyle(on ? Color.black : Color.white)
                .frame(width: 46, height: 46)
                .background(Circle().fill(on ? Color.white : Color.black.opacity(0.55)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private var infoPanel: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(model.camera.formatInfo)
            if let c = model.calibration, let lens = model.camera.zoom?.lens {
                let key = model.camera.selfie ? "front" : lens.key
                Text("Viewfinder calibration (\(model.camera.selfie ? "selfie" : "\(lens.mm) mm")): \(c.shots(key)) shots"
                     + (c.lastErrorEV(key).map { String(format: ", last shot off by %+.2f EV", $0) } ?? ""))
                Button("Reset viewfinder calibration") { c.reset() }.buttonStyle(.bordered)
            }
            if let r = model.renderer { Text(String(format: "Viewfinder GPU %.1f ms per frame", r.gpuMilliseconds)) }
        }
        .font(.caption2.monospaced())
        .padding(10)
        .background(.black.opacity(0.7), in: .rect(cornerRadius: 8))
        .padding(8)
    }

    // ------------------------------------------------------------ controls
    private func controls(camera: Bindable<CameraController>) -> some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                chip("EV \(evText)", selected: panel == .exposure) { panel = .exposure }
                chip(model.camera.whiteBalance == .auto ? "WB Auto" : "WB \(model.camera.whiteBalanceLabel)", selected: panel == .whiteBalance) { panel = .whiteBalance }
                Spacer()
            }
            switch panel {
            case .exposure:
                HStack {
                    Slider(value: camera.exposure, in: -3...3, step: 1.0 / 3.0)
                    Button("0") { model.camera.exposure = 0 }.buttonStyle(.bordered).controlSize(.small)
                }
            case .whiteBalance:
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(CameraController.WhiteBalance.allCases) { wb in
                            chip(wb.rawValue, selected: model.camera.whiteBalance == wb) { model.camera.whiteBalance = wb }
                        }
                    }
                }
                if model.camera.whiteBalance == .custom {
                    HStack(spacing: 10) {
                        Text("\(Int(model.camera.kelvin))K").monospacedDigit().frame(width: 50, alignment: .leading)
                        Slider(value: camera.kelvin, in: 2500...10000, step: 50)
                        Text("T\(Int(model.camera.tint))").monospacedDigit().frame(width: 34, alignment: .leading)
                        Slider(value: camera.tint, in: -50...50, step: 1).frame(width: 100)
                    }
                }
            }
        }
        .font(.footnote)
        .tint(.white)
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    private var evText: String {
        let v = model.camera.exposure
        return abs(v) < 0.01 ? "0" : String(format: "%+.1f", v)
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(selected ? Color.white.opacity(0.22) : Color.white.opacity(0.08), in: .capsule)
        }
        .buttonStyle(.plain)
    }

    // ------------------------------------------------------------ bottom
    private var bottomBar: some View {
        HStack {
            Button {
                if let s = model.shots.first { model.reviewing = s }
            } label: {
                Group {
                    if let t = model.lastThumbnail { Image(uiImage: t).resizable().scaledToFill() } else { Color(white: 0.12) }
                }
                .frame(width: 54, height: 54)
                .clipShape(.rect(cornerRadius: 8))
            }
            .disabled(model.shots.isEmpty)
            .frame(width: 76, alignment: .leading)
            Spacer()
            Button(action: shoot) {
                ZStack {
                    Circle().stroke(.white, lineWidth: 4).frame(width: 76, height: 76)
                    Circle().fill(.white).frame(width: 62, height: 62)
                }
            }
            .disabled(!model.camera.ready)
            .opacity(model.camera.ready ? 1 : 0.4)
            Spacer()
            Button { showRecipes = true } label: {         // the recipe new photos are taken with
                Text(model.recipes?.selected.name ?? "Recipe")
                    .font(.caption.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.75)
                    .padding(.horizontal, 6)
                    .frame(width: 76, height: 54)
                    .background(Color.white.opacity(0.1), in: .rect(cornerRadius: 12))
            }
            .foregroundStyle(.white)
            .disabled(model.recipes == nil)
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 8)
    }

    private func shoot() {
        guard model.camera.ready, !model.camera.switching else { return }
        model.camera.capture()
        withAnimation(.easeOut(duration: 0.05)) { flashShutter = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { withAnimation(.easeIn(duration: 0.15)) { flashShutter = false } }
    }
}
