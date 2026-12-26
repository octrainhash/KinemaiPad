import SwiftUI
import UniformTypeIdentifiers

struct VideoSurface: UIViewRepresentable {
    let view: UIView
    func makeUIView(context: Context) -> UIView { view }
    func updateUIView(_ v: UIView, context: Context) {}
}

func clock(_ s: Double) -> String {
    let t = Int(max(0, s))
    return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
}

struct PlayerView: View {
    let item: PlayItem
    @StateObject private var model = PlayerModel()
    @EnvironmentObject var library: Library
    @EnvironmentObject var engine: Engine
    @EnvironmentObject var router: Router
    @AppStorage("smooth") private var smooth = true
    @State private var controls = true
    @State private var scrub: Double?
    @State private var hideAt = Date().addingTimeInterval(4)
    @State private var pickSubtitle = false
    @State private var saveTick = 0
    private let ticker = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VideoSurface(view: model.container).ignoresSafeArea()
            Color.clear.contentShape(Rectangle()).ignoresSafeArea()
                .onTapGesture { withAnimation(.easeOut(duration: 0.2)) { controls.toggle() }; touch() }
            if model.failed {
                ContentUnavailableView("This video couldn't be played", systemImage: "exclamationmark.triangle",
                                       description: Text("Check that the link or torrent still works, then try again."))
                    .allowsHitTesting(false)
            } else if model.buffering && !model.ended {
                ProgressView().controlSize(.large).tint(.white).allowsHitTesting(false)
            }
            if controls { overlay.transition(.opacity) }
        }
        .statusBarHidden(!controls)
        .persistentSystemOverlays(controls ? .automatic : .hidden)
        .task {
            guard let url = engine.playURL(item.source) else { model.failed = true; return }
            if case .torrent = item.source { await engine.ensureRunning() }
            model.open(url, at: library.resumePoint(item.id))
        }
        .onDisappear { remember(); library.save(); model.close() }
        .onReceive(ticker) { now in
            saveTick += 1
            if saveTick % 10 == 0 { remember() }
            if controls, model.playing, scrub == nil, now > hideAt { withAnimation { controls = false } }
        }
        .fileImporter(isPresented: $pickSubtitle, allowedContentTypes: ["srt", "ass", "ssa", "vtt", "sub"].compactMap { UTType(filenameExtension: $0) }) { r in
            guard let u = try? r.get() else { return }
            let ok = u.startAccessingSecurityScopedResource()
            defer { if ok { u.stopAccessingSecurityScopedResource() } }
            let to = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + u.pathExtension)
            if (try? FileManager.default.copyItem(at: u, to: to)) != nil { model.addSubtitle(to) }
        }
    }

    private func touch() { hideAt = Date().addingTimeInterval(4) }
    private func remember() {
        if model.time > 5 { library.update(item, position: model.ended ? model.duration : model.time, duration: model.duration) }
    }

    private var overlay: some View {
        VStack {
            HStack(spacing: 20) {
                Button { router.playing = nil } label: { Image(systemName: "xmark").font(.title3.bold()).frame(width: 44, height: 44) }
                    .accessibilityLabel("Close player")
                Text(item.title).font(.headline).lineLimit(1)
                Spacer()
                Button { smooth.toggle(); touch(); model.restart() } label: {
                    Label(model.smoothActive ? "Smooth on" : "Smooth off", systemImage: model.smoothActive ? "wind" : "wind.circle")
                        .font(.subheadline.weight(.semibold)).padding(.horizontal, 14).frame(height: 36)
                        .background(model.smoothActive ? AnyShapeStyle(.tint) : AnyShapeStyle(.white.opacity(0.15)), in: Capsule())
                }
                trackMenu
            }
            Spacer()
            HStack(spacing: 56) {
                skip("gobackward.10", -10, "Back 10 seconds")
                Button { model.toggle(); touch() } label: {
                    Image(systemName: model.playing ? "pause.fill" : "play.fill").font(.system(size: 52)).frame(width: 80, height: 80)
                }.accessibilityLabel(model.playing ? "Pause" : "Play")
                skip("goforward.10", 10, "Forward 10 seconds")
            }
            Spacer()
            HStack(spacing: 14) {
                Text(clock(scrub ?? model.time)).monospacedDigit()
                Slider(value: Binding(get: { scrub ?? min(model.time, max(model.duration, 1)) }, set: { scrub = $0; touch() }),
                       in: 0...max(model.duration, 1)) { editing in
                    if !editing, let s = scrub { model.seek(to: s); scrub = nil; touch() }
                }
                .disabled(model.duration <= 0)
                .accessibilityLabel("Position")
                Text(model.duration > 0 ? clock(model.duration) : "Live").monospacedDigit()
            }.font(.footnote)
        }
        .foregroundStyle(.white)
        .padding(24)
        .background(LinearGradient(colors: [.black.opacity(0.65), .black.opacity(0.15), .black.opacity(0.7)], startPoint: .top, endPoint: .bottom)
            .ignoresSafeArea().allowsHitTesting(false))
    }

    private func skip(_ icon: String, _ s: Double, _ label: String) -> some View {
        Button { model.seek(to: model.time + s); touch() } label: { Image(systemName: icon).font(.system(size: 34)).frame(width: 60, height: 60) }
            .accessibilityLabel(label)
    }

    private var trackMenu: some View {
        Menu {
            Menu("Audio") {
                ForEach(model.audioTracks) { t in
                    Button { model.choose(audio: t.id) } label: { check(t.name, t.id == model.audioTrack) }
                }
            }
            Menu("Subtitles") {
                ForEach(model.subtitleTracks) { t in
                    Button { model.choose(subtitle: t.id) } label: { check(t.name, t.id == model.subtitleTrack) }
                }
                Button("Open subtitle file…", systemImage: "folder") { pickSubtitle = true }
            }
            Menu("Speed") {
                ForEach([0.5, 0.75, 1, 1.25, 1.5, 2] as [Float], id: \.self) { r in
                    Button { model.setSpeed(r) } label: { check("\(r.formatted())×", r == model.speed) }
                }
            }
        } label: { Image(systemName: "captions.bubble").font(.title3).frame(width: 44, height: 44) }
        .accessibilityLabel("Audio, subtitles and speed")
    }

    @ViewBuilder private func check(_ s: String, _ on: Bool) -> some View {
        if on { Label(s, systemImage: "checkmark") } else { Text(s) }
    }
}
