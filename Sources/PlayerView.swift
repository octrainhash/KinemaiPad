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

/// Position bar that also shows what's already buffered.
struct SeekBar: View {
    let time: Double, duration: Double, cachedTo: Double
    let chapters: [Chapter]
    @Binding var scrub: Double?
    let done: (Double) -> Void
    var body: some View {
        GeometryReader { g in
            let w = g.size.width, d = max(duration, 1), now = scrub ?? time
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.2))
                Capsule().fill(.white.opacity(0.35)).frame(width: w * min(max(cachedTo, now) / d, 1))
                Capsule().fill(.tint).frame(width: w * min(now / d, 1))
                ForEach(chapters.dropFirst()) { c in
                    Rectangle().fill(.black.opacity(0.7)).frame(width: 2).offset(x: w * min(c.time / d, 1))
                }
            }
            .frame(height: scrub == nil ? 6 : 10).frame(maxHeight: .infinity)
            .overlay(alignment: .leading) {
                Circle().fill(.white).frame(width: scrub == nil ? 16 : 24).offset(x: w * min(now / d, 1) - (scrub == nil ? 8 : 12))
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { scrub = min(max($0.location.x / w, 0), 1) * d }
                .onEnded { done(min(max($0.location.x / w, 0), 1) * d); scrub = nil })
        }
        .frame(height: 44)
        .accessibilityElement().accessibilityLabel("Position").accessibilityValue(clock(time))
        .accessibilityAdjustableAction { done(time + ($0 == .increment ? 10 : -10)) }
    }
}

struct PlayerView: View {
    @State var item: PlayItem
    @StateObject private var model = PlayerModel()
    @EnvironmentObject var library: Library
    @EnvironmentObject var engine: Engine
    @EnvironmentObject var downloads: Downloads
    @EnvironmentObject var router: Router
    @AppStorage("smooth") private var smooth = true
    @AppStorage("showStats") private var showStats = false
    @AppStorage("autoNext") private var autoNext = true
    @State private var controls = true
    @State private var scrub: Double?
    @State private var hideAt = Date().addingTimeInterval(4)
    @State private var pickSubtitle = false
    @State private var options = false
    @State private var saveTick = 0
    @State private var brightness: CGFloat?
    @State private var hint: String?
    @State private var hintUntil = Date.distantPast
    @State private var dragStart: (mode: Int, value: Double)?
    private let ticker = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private var next: PlayItem? {
        guard let i = router.queue.firstIndex(where: { $0.id == item.id }), i + 1 < router.queue.count else { return nil }
        return router.queue[i + 1]
    }

    var body: some View {
        GeometryReader { g in
            ZStack {
                Color.black
                VideoSurface(view: model.container)
                gestures(g.size)
                if let f = model.failure {
                    ContentUnavailableView {
                        Label("This video couldn't be played", systemImage: "exclamationmark.triangle")
                    } description: { Text(f) } actions: { Button("Try again") { begin() }.buttonStyle(.borderedProminent) }
                } else if model.buffering {
                    ProgressView().controlSize(.large).tint(.white).allowsHitTesting(false)
                }
                if let hint {
                    Text(hint).font(.title2.bold().monospacedDigit()).padding(.horizontal, 22).padding(.vertical, 12)
                        .background(.black.opacity(0.65), in: Capsule()).allowsHitTesting(false)
                        .frame(maxHeight: .infinity, alignment: .top).padding(.top, 90)
                }
                if showStats {
                    Text(model.stats).font(.caption.monospaced()).padding(12).background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 8))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(.top, 90).padding(.leading, 24).allowsHitTesting(false)
                }
                if controls { overlay.padding(g.safeAreaInsets).transition(.opacity) }
            }
            .ignoresSafeArea()
        }
        .foregroundStyle(.white)
        .statusBarHidden(!controls)
        .persistentSystemOverlays(controls ? .automatic : .hidden)
        .onAppear { begin() }
        .onDisappear { remember(); library.save(); model.close(); if let b = brightness { UIScreen.main.brightness = b } }
        .onReceive(ticker) { now in
            saveTick += 1
            if saveTick % 10 == 0 { remember() }
            if now > hintUntil { hint = nil }
            if controls, model.playing, scrub == nil, !options, now > hideAt { withAnimation { controls = false } }
        }
        .onChange(of: model.ended) { _, e in if e, autoNext, let n = next { play(n) } }
        .sheet(isPresented: $options) { PlayerOptions(model: model, showStats: $showStats, pickSubtitle: $pickSubtitle).presentationDetents([.medium, .large]) }
        .fileImporter(isPresented: $pickSubtitle, allowedContentTypes: ["srt", "ass", "ssa", "vtt", "sub", "sup"].compactMap { UTType(filenameExtension: $0) }) { r in
            guard let u = try? r.get() else { return }
            let ok = u.startAccessingSecurityScopedResource()
            defer { if ok { u.stopAccessingSecurityScopedResource() } }
            let to = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + u.pathExtension)
            if (try? FileManager.default.copyItem(at: u, to: to)) != nil { model.addSubtitle(to) }
        }
    }

    private func begin() {
        guard let url = downloads.localURL(item.id) ?? engine.playURL(item.source) else { model.failure = "This link isn't valid."; return }
        model.open(url, title: item.title, at: library.resumePoint(item.id))
    }
    private func play(_ n: PlayItem) { remember(); item = n; begin(); touch() }
    private func touch() { hideAt = Date().addingTimeInterval(4) }
    private func say(_ s: String) { hint = s; hintUntil = Date().addingTimeInterval(1) }
    private func remember() {
        if model.time > 5 { library.update(item, position: model.ended ? model.duration : model.time, duration: model.duration) }
    }

    /// Tap: controls. Double tap: skip. Drag across: seek. Drag up or down: brightness (left), volume (right). Pinch: fill.
    private func gestures(_ size: CGSize) -> some View {
        Color.clear.contentShape(Rectangle())
            .gesture(SpatialTapGesture(count: 2).onEnded { t in
                let x = t.location.x / max(size.width, 1)
                if x < 0.35 { model.skip(-10); say("−10 s") } else if x > 0.65 { model.skip(10); say("+10 s") } else { model.toggle() }
            }.exclusively(before: TapGesture().onEnded { withAnimation(.easeOut(duration: 0.2)) { controls.toggle() }; touch() }))
            .simultaneousGesture(DragGesture(minimumDistance: 24)
                .onChanged { v in
                    if v.startLocation.y < 60 || v.startLocation.y > size.height - 60 { return } // leave the system edges alone
                    let dx = v.translation.width, dy = v.translation.height
                    if dragStart == nil {
                        if abs(dx) > abs(dy) { dragStart = (0, model.time) }
                        else if v.startLocation.x < size.width / 2 { dragStart = (1, Double(UIScreen.main.brightness)); if brightness == nil { brightness = UIScreen.main.brightness } }
                        else { dragStart = (2, model.volume) }
                    }
                    guard let s = dragStart else { return }
                    switch s.mode {
                    case 0:
                        guard model.duration > 0 else { return }
                        let t = min(max(s.value + dx / size.width * 180, 0), model.duration)
                        scrub = t; say("\(clock(t))  (\(dx < 0 ? "−" : "+")\(clock(abs(t - s.value))))")
                    case 1: UIScreen.main.brightness = CGFloat(min(max(s.value - Double(dy / size.height), 0), 1)); say("Brightness \(Int(UIScreen.main.brightness * 100))%")
                    default: model.setVolume(s.value - dy / size.height * 150); say("Volume \(Int(model.volume))%")
                    }
                }
                .onEnded { _ in
                    if dragStart?.mode == 0, let t = scrub { model.seek(to: t) }
                    scrub = nil; dragStart = nil
                })
            .simultaneousGesture(MagnifyGesture().onEnded { v in
                let f = v.magnification > 1; model.setFill(f); say(f ? "Fill screen" : "Fit screen")
            })
            .accessibilityLabel("Video").accessibilityAddTraits(.isButton)
    }

    private var overlay: some View {
        VStack {
            HStack(spacing: 12) {
                Button { router.playing = nil } label: { icon("xmark") }.accessibilityLabel("Close player")
                Text(item.title).font(.headline).lineLimit(1)
                Spacer()
                Button { smooth.toggle(); touch(); model.restart() } label: {
                    Label(model.smoothActive ? "Smooth on" : "Smooth off", systemImage: "wind")
                        .font(.subheadline.weight(.semibold)).padding(.horizontal, 14).frame(height: 40)
                        .background(model.smoothActive ? AnyShapeStyle(.tint) : AnyShapeStyle(.white.opacity(0.15)), in: Capsule())
                }
                Button { model.setFill(!model.fill); touch() } label: { icon(model.fill ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right") }
                    .accessibilityLabel(model.fill ? "Fit to screen" : "Fill screen")
                Button { options = true } label: { icon("slider.horizontal.3") }.accessibilityLabel("Audio, subtitles and more")
            }
            Spacer()
            HStack(spacing: 48) {
                big("gobackward.10", 34, "Back 10 seconds") { model.skip(-10) }
                big(model.playing ? "pause.fill" : "play.fill", 54, model.playing ? "Pause" : "Play") { model.toggle() }
                big("goforward.10", 34, "Forward 10 seconds") { model.skip(10) }
            }
            Spacer()
            HStack(spacing: 14) {
                Text(clock(scrub ?? model.time)).monospacedDigit()
                SeekBar(time: model.time, duration: model.duration, cachedTo: model.cachedTo, chapters: model.chapters, scrub: $scrub) { model.seek(to: $0); touch() }
                    .disabled(model.duration <= 0)
                Text(model.duration > 0 ? "−" + clock(model.duration - (scrub ?? model.time)) : "Live").monospacedDigit()
                if let n = next { Button { play(n) } label: { icon("forward.end.fill") }.accessibilityLabel("Next: \(n.title)") }
            }.font(.footnote)
        }
        .padding(.horizontal, 24).padding(.vertical, 16)
        .background(LinearGradient(colors: [.black.opacity(0.65), .black.opacity(0.1), .black.opacity(0.7)], startPoint: .top, endPoint: .bottom).allowsHitTesting(false))
    }
    private func icon(_ n: String) -> some View { Image(systemName: n).font(.title3.weight(.semibold)).frame(width: 44, height: 44).contentShape(Rectangle()) }
    private func big(_ n: String, _ s: CGFloat, _ label: String, _ f: @escaping () -> Void) -> some View {
        Button { f(); touch() } label: { Image(systemName: n).font(.system(size: s)).frame(width: 84, height: 84).contentShape(Rectangle()) }.accessibilityLabel(label)
    }
}

struct PlayerOptions: View {
    @ObservedObject var model: PlayerModel
    @Binding var showStats: Bool
    @Binding var pickSubtitle: Bool
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                Section("Audio") {
                    Picker("Track", selection: Binding(get: { model.audioTrack }, set: { model.choose(audio: $0) })) {
                        ForEach(model.tracks.filter(\.audio)) { Text($0.name).tag($0.id) }
                        Text("Off").tag("no")
                    }
                    Stepper("Delay: \(Int(model.audioDelay)) ms", value: Binding(get: { model.audioDelay }, set: { model.setAudioDelay($0) }), in: -2000...2000, step: 50)
                }
                Section("Subtitles") {
                    Picker("Track", selection: Binding(get: { model.subtitleTrack }, set: { model.choose(subtitle: $0) })) {
                        Text("Off").tag("no")
                        ForEach(model.tracks.filter { !$0.audio }) { Text($0.name).tag($0.id) }
                    }
                    Button("Open subtitle file…") { dismiss(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { pickSubtitle = true } }
                    Stepper("Size: \(Int(model.subScale * 100))%", value: Binding(get: { model.subScale }, set: { model.setSubScale($0) }), in: 0.5...2.5, step: 0.1)
                    Stepper("Height: \(Int(100 - model.subPos))%", value: Binding(get: { 100 - model.subPos }, set: { model.setSubPos(100 - $0) }), in: 0...60, step: 2)
                    Stepper("Delay: \(String(format: "%.1f", model.subDelay)) s", value: Binding(get: { model.subDelay }, set: { model.setSubDelay($0) }), in: -60...60, step: 0.1)
                }
                Section("Playback") {
                    Picker("Speed", selection: Binding(get: { model.speed }, set: { model.setSpeed($0) })) {
                        ForEach([0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 3], id: \.self) { Text("\($0.formatted())×").tag($0) }
                    }
                    Toggle("Show playback details", isOn: $showStats)
                }
                if !model.chapters.isEmpty {
                    Section("Chapters") {
                        ForEach(model.chapters) { c in Button { model.seek(to: c.time); dismiss() } label: { LabeledContent(c.title, value: clock(c.time)) } }
                    }
                }
            }
            .navigationTitle("Player").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}
