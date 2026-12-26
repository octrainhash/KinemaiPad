import Foundation
import Combine
import UIKit
import MetalKit
import MediaPlayer
import AVFoundation
import Libmpv

/// mpv resizes its layer to 1x1 while finishing a frame and turns HDR on from its own thread; both need care on iOS.
final class DirectLayer: CAMetalLayer {
    override var drawableSize: CGSize {
        get { super.drawableSize }
        set { if newValue.width > 1 && newValue.height > 1 { super.drawableSize = newValue } }
    }
    override var wantsExtendedDynamicRangeContent: Bool {
        get { super.wantsExtendedDynamicRangeContent }
        set {
            if Thread.isMainThread { super.wantsExtendedDynamicRangeContent = newValue }
            else { DispatchQueue.main.async { self.setHDR(newValue) } }
        }
    }
    private func setHDR(_ v: Bool) { super.wantsExtendedDynamicRangeContent = v }
}

final class DirectView: UIView {
    let metal = DirectLayer()
    override init(frame: CGRect) {
        super.init(frame: frame)
        metal.framebufferOnly = true
        metal.backgroundColor = UIColor.black.cgColor
        metal.contentsScale = UIScreen.main.nativeScale
        layer.addSublayer(metal)
    }
    required init?(coder: NSCoder) { nil }
    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        metal.frame = bounds
        metal.drawableSize = CGSize(width: bounds.width * metal.contentsScale, height: bounds.height * metal.contentsScale)
        CATransaction.commit()
    }
}

@MainActor final class PlayerModel: ObservableObject {
    @Published var time = 0.0
    @Published var duration = 0.0
    @Published var cachedTo = 0.0
    @Published var playing = false
    @Published var buffering = true
    @Published var ended = false
    @Published var failure: String?
    @Published var smoothActive = false
    @Published var tracks: [Track] = []
    @Published var chapters: [Chapter] = []
    @Published var audioTrack = ""
    @Published var subtitleTrack = ""
    @Published var stats = ""
    @Published var speed = 1.0
    @Published var fill = false
    @Published var volume = 100.0
    @Published var subScale = UserDefaults.standard.object(forKey: "subScale") as? Double ?? 1
    @Published var subPos = UserDefaults.standard.object(forKey: "subPos") as? Double ?? 100
    @Published var subDelay = 0.0
    @Published var audioDelay = UserDefaults.standard.double(forKey: "audioOffset")

    let container = UIView()
    private(set) var core: MPVCore?
    private(set) var renderer: SmoothRenderer?
    private var feeder: FrameFeeder?
    private var driver: SmoothViewDriver?
    private var surface: UIView?
    private var timer: Timer?
    private var ticks = 0
    private var url: URL?
    private var title = ""
    private var observers: [NSObjectProtocol] = []
    private var resumeAfterInterruption = false

    func open(_ url: URL, title: String, at seconds: Double) {
        self.url = url; self.title = title
        #if targetEnvironment(simulator)
        SimTest.player = self
        #endif
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        container.backgroundColor = .black
        subDelay = 0
        start(at: seconds)
        guard timer == nil else { return }
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        observe()
    }

    private func start(at seconds: Double, extra: String = "") {
        guard let url else { return }
        teardown()
        let d = UserDefaults.standard
        let wantSmooth = d.object(forKey: "smooth") as? Bool ?? true
        let bufferMB = d.object(forKey: "bufferMB") as? Int ?? 200
        #if targetEnvironment(simulator)
        let decoder = "no"
        #else
        let decoder = "videotoolbox,videotoolbox-copy"
        #endif

        var o: [String: String] = [
            "config": "no", "terminal": "no", "input-default-bindings": "no", "input-vo-keyboard": "no",
            "idle": "yes", "keep-open": "yes", "osd-level": "0", "hwdec": decoder,
            // Rolling buffer. After a stall mpv pauses sound and picture together and resumes
            // them together; nothing is sped up to catch up.
            "cache": "yes", "demuxer-max-bytes": "\(bufferMB)MiB", "demuxer-max-back-bytes": "\(max(50, bufferMB / 4))MiB",
            "cache-pause": "yes", "cache-pause-initial": "yes", "cache-pause-wait": "2", "network-timeout": "60",
            "stream-lavf-o": "reconnect=1,reconnect_streamed=1,reconnect_on_network_error=1,reconnect_delay_max=8",
            // In this mode mpv times video to the sound and never resamples the sound.
            "video-sync": "audio", "audio-pitch-correction": "yes", "ao": "audiounit",
            // Picture quality
            "scale": "spline36", "cscale": "spline36", "dscale": "mitchell", "correct-downscaling": "yes",
            "deband": "yes", "dither-depth": "8", "tone-mapping": "bt.2390",
            // Subtitles
            "sub-auto": "no", "demuxer-mkv-subtitle-preroll": "yes", "sub-font": "Helvetica Neue", "sub-scale": "\(subScale)", "sub-pos": "\(Int(subPos))",
            "sub-delay": "\(subDelay)", "subs-with-matching-audio": "forced", "speed": "\(speed)", "volume": "\(volume)", "volume-max": "150",
            "panscan": fill ? "1" : "0"
        ]
        let langs = Locale.preferredLanguages.map { String($0.prefix(2)) }
        o["slang"] = langs.joined(separator: ","); o["alang"] = d.string(forKey: "audioLanguage") ?? ""

        let view = MTKView(frame: container.bounds)
        if wantSmooth, let r = SmoothRenderer(view: view) {
            let feed = FrameFeeder(r)
            o["vo"] = "libmpv"
            o["audio-delay"] = "\(audioDelay / 1000 + SmoothRenderer.latency)"
            if let c = MPVCore(options: o) {
                let software = d.bool(forKey: "softwareVideo")
                if feed.attach(c.handle, software: software) {
                    // If this device can't draw the fast way, remember that and carry on the slow way.
                    if !software { feed.onFailure = { [weak self] in MainActor.assumeIsolated { UserDefaults.standard.set(true, forKey: "softwareVideo"); self?.restart() } } }
                    let drv = SmoothViewDriver(r)
                    drv.onResize = { [weak feed] w, h in feed?.resize(w, h) }
                    view.delegate = drv
                    surface = view; core = c; renderer = r; feeder = feed; driver = drv; smoothActive = true
                } else { c.close(keeping: nil) }
            }
        }
        if core == nil {
            let v = DirectView(frame: container.bounds)
            o["vo"] = "gpu-next"; o["gpu-api"] = "vulkan"; o["gpu-context"] = "moltenvk"
            o["dither-depth"] = "auto"
            o["audio-delay"] = "\(audioDelay / 1000)"
            if UIScreen.main.potentialEDRHeadroom > 1 { o["target-colorspace-hint"] = "yes" }
            core = MPVCore(options: o) { h in
                var id = Int64(Int(bitPattern: Unmanaged.passUnretained(v.metal).toOpaque()))
                mpv_set_option(h, "wid", MPV_FORMAT_INT64, &id)
            }
            surface = v; smoothActive = false
        }
        guard let core, let surface else { failure = "The player couldn't start."; return }
        surface.frame = container.bounds
        surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(surface)
        if let m = surface as? MTKView { m.layoutIfNeeded(); feeder?.resize(Int(m.drawableSize.width), Int(m.drawableSize.height)) }

        core.onEvent = { [weak self] e in MainActor.assumeIsolated { self?.handle(e) } }
        ended = false; failure = nil; buffering = true; time = seconds; duration = 0; tracks = []; chapters = []
        var opts = seconds > 5 ? ["start=\(Int(seconds))"] : []
        if !extra.isEmpty { opts.append(extra) }
        core.command("loadfile", url.isFileURL ? url.path : url.absoluteString, "replace", "-1", opts.joined(separator: ","))
        core.set("pause", false)
        UIApplication.shared.isIdleTimerDisabled = true
    }

    /// Reopens at the same spot with the same tracks, for settings that are fixed at start.
    func restart() {
        var extra: [String] = []
        if !audioTrack.isEmpty { extra.append("aid=\(audioTrack)") }
        if !subtitleTrack.isEmpty { extra.append("sid=\(subtitleTrack)") }
        start(at: time, extra: extra.joined(separator: ","))
    }

    private func teardown() {
        (surface as? MTKView)?.delegate = nil
        feeder?.detach()
        core?.close(keeping: surface)
        surface?.removeFromSuperview()
        core = nil; feeder = nil; renderer = nil; driver = nil; surface = nil
    }

    func close() {
        timer?.invalidate(); timer = nil
        observers.forEach(NotificationCenter.default.removeObserver); observers = []
        let c = MPRemoteCommandCenter.shared()
        for r in [c.playCommand, c.pauseCommand, c.togglePlayPauseCommand, c.skipForwardCommand, c.skipBackwardCommand, c.changePlaybackPositionCommand] as [MPRemoteCommand] { r.removeTarget(nil) }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        teardown()
        UIApplication.shared.isIdleTimerDisabled = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func handle(_ e: MPVCore.Event) {
        switch e {
        case .loaded: failure = nil
        case .ended(let error): if let error { failure = error; buffering = false }
        case .changed: ticks = 0; tick()
        }
    }

    private func tick() {
        guard let core else { return }
        let full = ticks % 4 == 0
        ticks += 1
        core.snapshot(full: full) { [weak self, weak core] s in
            MainActor.assumeIsolated {
                guard let self, let core, core === self.core else { return }
                if s.time > 0 || !self.buffering { self.time = s.time }
                if s.duration > 0 { self.duration = s.duration }
                self.cachedTo = s.cachedTo
                self.playing = !s.paused && !s.ended
                self.ended = s.ended
                self.buffering = self.failure == nil && !s.ended && !s.paused && (s.waiting || s.seeking || s.idle)
                if full, self.feeder?.usesGPU == true, core.log.contains(where: { $0.contains("compile log (status=0)") || $0.contains("link log (status=0)") }), let f = self.feeder?.onFailure {
                    self.feeder?.onFailure = nil; f(); return
                }
                if full {
                    self.audioTrack = s.aid; self.subtitleTrack = s.sid
                    if self.tracks != s.tracks { self.tracks = s.tracks }
                    if self.chapters != s.chapters { self.chapters = s.chapters }
                    var line = s.stats
                    if let c = self.renderer?.counts { line += "\nSmooth motion: \(c.0) real frames, \(c.2) created" + "  (\(self.feeder?.mode ?? "")\(self.feeder.map { $0.note.isEmpty ? "" : ", " + $0.note } ?? ""))" }
                    self.stats = line
                    self.updateNowPlaying()
                }
            }
        }
    }

    // MARK: Controls

    func toggle() {
        guard let core else { return }
        if ended { seek(to: 0); core.set("pause", false) } else { core.set("pause", playing) }
        playing.toggle()
        UIApplication.shared.isIdleTimerDisabled = playing
    }
    func pause() { core?.set("pause", true); playing = false }

    func seek(to s: Double, exact: Bool = true) {
        let t = max(0, duration > 0 ? min(s, duration - 0.5) : s)
        core?.command("seek", String(format: "%.3f", t), exact ? "absolute+exact" : "absolute+keyframes")
        time = t; ended = false
    }
    func skip(_ s: Double) { seek(to: time + s) }
    func setSpeed(_ r: Double) { speed = r; core?.set("speed", r) }
    func setVolume(_ v: Double) { volume = min(max(v, 0), 150); core?.set("volume", volume) }
    func setFill(_ f: Bool) { fill = f; core?.set("panscan", f ? 1.0 : 0.0) }
    func choose(audio id: String) { audioTrack = id; core?.set("aid", id) }
    func choose(subtitle id: String) { subtitleTrack = id; core?.set("sid", id) }
    func addSubtitle(_ url: URL) { core?.command("sub-add", url.path, "select") }
    func setSubScale(_ v: Double) { subScale = v; core?.set("sub-scale", v); UserDefaults.standard.set(v, forKey: "subScale") }
    func setSubPos(_ v: Double) { subPos = v; core?.set("sub-pos", v); UserDefaults.standard.set(v, forKey: "subPos") }
    func setSubDelay(_ v: Double) { subDelay = v; core?.set("sub-delay", v) }
    /// mpv re-times the picture to match, so the sound itself isn't changed.
    func setAudioDelay(_ ms: Double) {
        audioDelay = ms
        core?.set("audio-delay", ms / 1000 + (smoothActive ? SmoothRenderer.latency : 0))
        UserDefaults.standard.set(ms, forKey: "audioOffset")
    }

    // MARK: Background, interruptions, lock screen

    private func observe() {
        func on(_ n: Notification.Name, _ f: @escaping @MainActor (Notification) -> Void) {
            observers.append(NotificationCenter.default.addObserver(forName: n, object: nil, queue: .main) { x in MainActor.assumeIsolated { f(x) } })
        }
        on(UIApplication.didEnterBackgroundNotification) { [weak self] _ in
            guard let self else { return }
            self.feeder?.setPaused(true)
            if UserDefaults.standard.bool(forKey: "backgroundAudio") { self.core?.set("vid", "no") } else { self.pause(); if !self.smoothActive { self.core?.set("vid", "no") } }
        }
        on(UIApplication.willEnterForegroundNotification) { [weak self] _ in
            guard let self else { return }
            self.feeder?.setPaused(false)
            self.core?.set("vid", "auto")
            if let m = self.surface as? MTKView { self.feeder?.resize(Int(m.drawableSize.width), Int(m.drawableSize.height)) }
        }
        on(AVAudioSession.interruptionNotification) { [weak self] n in
            guard let self, let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
            if raw == AVAudioSession.InterruptionType.began.rawValue { self.resumeAfterInterruption = self.playing; self.pause() }
            else if self.resumeAfterInterruption { try? AVAudioSession.sharedInstance().setActive(true); self.core?.set("pause", false) }
        }
        on(AVAudioSession.routeChangeNotification) { [weak self] n in
            // Headphones pulled out: stop, like every other player.
            if n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue { self?.pause() }
        }
        let c = MPRemoteCommandCenter.shared()
        c.skipForwardCommand.preferredIntervals = [10]; c.skipBackwardCommand.preferredIntervals = [10]
        func remote(_ r: MPRemoteCommand, _ f: @escaping @MainActor (MPRemoteCommandEvent) -> Void) {
            r.addTarget { e in DispatchQueue.main.async { MainActor.assumeIsolated { f(e) } }; return .success }
        }
        remote(c.playCommand) { [weak self] _ in self?.core?.set("pause", false) }
        remote(c.pauseCommand) { [weak self] _ in self?.pause() }
        remote(c.togglePlayPauseCommand) { [weak self] _ in self?.toggle() }
        remote(c.skipForwardCommand) { [weak self] _ in self?.skip(10) }
        remote(c.skipBackwardCommand) { [weak self] _ in self?.skip(-10) }
        remote(c.changePlaybackPositionCommand) { [weak self] e in if let p = e as? MPChangePlaybackPositionCommandEvent { self?.seek(to: p.positionTime) } }
    }

    private func updateNowPlaying() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: title, MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: time, MPNowPlayingInfoPropertyPlaybackRate: playing ? speed : 0
        ]
    }
}
