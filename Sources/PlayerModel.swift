import Foundation
import Combine
import UIKit
import MetalKit
import MobileVLCKit

struct Track: Identifiable, Hashable { let id: Int32; let name: String }

@MainActor final class PlayerModel: ObservableObject {
    @Published var time = 0.0
    @Published var duration = 0.0
    @Published var playing = false
    @Published var buffering = true
    @Published var ended = false
    @Published var failed = false
    @Published var smoothActive = false
    @Published var audioTracks: [Track] = []
    @Published var subtitleTracks: [Track] = []
    @Published var audioTrack: Int32 = -1
    @Published var subtitleTrack: Int32 = -1
    @Published var speed: Float = 1

    let container = UIView()
    private var player: VLCMediaPlayer?
    private var metalView: MTKView?
    private var driver: SmoothViewDriver?
    private var timer: Timer?
    private var url: URL?
    private var resumeAt = 0.0

    private var lastTime = 0.0
    private var lastAdvance = Date()
    private var stalled = false
    private var quietUntil = Date.distantPast

    func open(_ url: URL, at seconds: Double) {
        self.url = url
        start(at: seconds)
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        UIApplication.shared.isIdleTimerDisabled = true
    }

    /// Built outside the main actor because VLC calls it on its own video thread.
    nonisolated private static func makeTap(_ renderer: SmoothRenderer) -> VLCFrameTap {
        let tap = VLCFrameTap()
        tap.onFrame = { px, w, h, stride in
            renderer.push(px, width: Int(w), height: Int(h), stride: Int(stride))
        }
        return tap
    }

    private func start(at seconds: Double) {
        guard let url else { return }
        teardown()
        container.backgroundColor = .black
        let d = UserDefaults.standard
        let wantSmooth = d.object(forKey: "smooth") as? Bool ?? true
        var renderer: SmoothRenderer?
        let view = MTKView(frame: container.bounds)
        if wantSmooth, VLCFrameTap.isAvailable() { renderer = SmoothRenderer(view: view) }

        // Everything that affects sound is fixed here, before playback starts.
        // "audio-resampler=none" removes the part of VLC that speeds sound up (and raises
        // its pitch) to catch up after buffering. The iOS audio output converts sample
        // rates itself, so nothing else depends on it.
        let offset = Int(d.double(forKey: "audioOffset")) + (renderer != nil ? Int(SmoothRenderer.latency * 1000) : 0)
        let cache = d.object(forKey: "cacheMs") as? Int ?? 3000
        let p = VLCMediaPlayer(options: ["--audio-resampler=none", "--audio-time-stretch",
                                         "--audio-desync=\(offset)", "--network-caching=\(cache)"])
        let media = VLCMedia(url: url)
        media.addOption(":network-caching=\(cache)")
        if seconds > 5 { media.addOption(":start-time=\(Int(seconds))") }
        p.media = media

        if let renderer {
            let tap = Self.makeTap(renderer)
            if tap.attach(to: p) {
                let drv = SmoothViewDriver(renderer)
                view.delegate = drv
                view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                container.addSubview(view)
                metalView = view; driver = drv
                smoothActive = true
            }
        }
        if metalView == nil {
            let v = UIView(frame: container.bounds)
            v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.addSubview(v)
            p.drawable = v
            smoothActive = false
        }
        player = p
        resumeAt = seconds
        time = seconds; lastTime = seconds
        ended = false; failed = false; buffering = true; stalled = false
        quietUntil = Date().addingTimeInterval(4)
        p.play()
        if speed != 1 { p.rate = speed }
    }

    /// Reopens at the same spot, used when a setting that must be fixed up front changes.
    func restart() {
        let a = audioTrack, s = subtitleTrack
        start(at: time)
        Task {
            try? await Task.sleep(for: .seconds(2))
            if a > 0 { choose(audio: a) }
            if s != -1 { choose(subtitle: s) }
        }
    }

    private func teardown() {
        player?.stop()
        player = nil
        metalView?.delegate = nil
        metalView = nil; driver = nil
        container.subviews.forEach { $0.removeFromSuperview() }
    }

    func close() {
        timer?.invalidate(); timer = nil
        teardown()
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func tick() {
        guard let p = player else { return }
        playing = p.isPlaying
        switch p.state {
        case .ended: ended = true; buffering = false
        case .error: failed = true; buffering = false
        default: break
        }
        if let len = p.media?.length.intValue, len > 0 { duration = Double(len) / 1000 }
        let now = Double(p.time.intValue) / 1000
        if now > 0, abs(now - lastTime) > 0.001 {
            lastTime = now; time = now; lastAdvance = Date(); buffering = false
            if stalled { stalled = false; cleanResync(p) }
        } else if p.state != .paused, !ended, !failed, Date().timeIntervalSince(lastAdvance) > 1.2 {
            buffering = true
            if Date() > quietUntil { stalled = true }
        } else if p.state == .paused {
            lastAdvance = Date(); buffering = false
        }
        audioTracks = tracks(p.audioTrackNames, p.audioTrackIndexes)
        subtitleTracks = tracks(p.videoSubTitlesNames, p.videoSubTitlesIndexes)
        audioTrack = p.currentAudioTrackIndex
        subtitleTrack = p.currentVideoSubTitleIndex
    }

    /// After the network catches up, empty VLC's buffers once so sound and picture restart
    /// together at normal speed instead of one chasing the other.
    private func cleanResync(_ p: VLCMediaPlayer) {
        guard Date() > quietUntil, duration > 0 else { return }
        quietUntil = Date().addingTimeInterval(10)
        p.time = VLCTime(int: p.time.intValue)
    }

    private func tracks(_ names: [Any], _ ids: [Any]) -> [Track] {
        zip(names, ids).compactMap { n, i in (i as? NSNumber).map { Track(id: $0.int32Value, name: "\(n)") } }
    }

    func toggle() {
        guard let p = player else { return }
        if ended { start(at: 0) } else if p.isPlaying { p.pause() } else { p.play() }
    }

    func seek(to s: Double) {
        guard let p = player else { return }
        let t = max(0, duration > 0 ? min(s, duration - 1) : s)
        quietUntil = Date().addingTimeInterval(4)
        if ended { start(at: t); return }
        p.time = VLCTime(int: Int32(t * 1000))
        time = t
    }

    func setSpeed(_ r: Float) { speed = r; player?.rate = r }
    func choose(audio id: Int32) { player?.currentAudioTrackIndex = id }
    func choose(subtitle id: Int32) { player?.currentVideoSubTitleIndex = id }
    func addSubtitle(_ url: URL) { _ = player?.addPlaybackSlave(url, type: .subtitle, enforce: true) }
}
