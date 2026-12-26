import Foundation
import Libmpv

struct Track: Identifiable, Hashable { let id: String; let audio: Bool; let name: String }
struct Chapter: Identifiable, Hashable { let id: Int; let time: Double; let title: String }

/// A thin, safe wrapper around one mpv instance.
final class MPVCore {
    enum Event { case loaded, ended(error: String?), changed(String) }
    let handle: OpaquePointer
    var onEvent: ((Event) -> Void)?        // called on the main thread
    private let events = DispatchQueue(label: "kinema.mpv.events")
    private var closed = false
    private(set) var log: [String] = []

    init?(options: [String: String], before: (OpaquePointer) -> Void = { _ in }) {
        guard let h = mpv_create() else { return nil }
        handle = h
        mpv_request_log_messages(h, "warn")
        for (k, v) in options where mpv_set_option_string(h, k, v) < 0 { log.append("option refused: \(k)=\(v)") }
        before(h)
        guard mpv_initialize(h) >= 0 else { mpv_terminate_destroy(h); return nil }
        for n in ["pause", "paused-for-cache", "seeking", "eof-reached", "track-list", "chapter-list", "aid", "sid"] {
            mpv_observe_property(h, 0, n, MPV_FORMAT_NONE)
        }
        mpv_set_wakeup_callback(h, { p in
            guard let p else { return }
            let me = Unmanaged<MPVCore>.fromOpaque(p).takeUnretainedValue()
            me.events.async { me.drain() }
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    private func drain() {
        while !closed, let e = mpv_wait_event(handle, 0)?.pointee, e.event_id != MPV_EVENT_NONE {
            var out: Event?
            switch e.event_id {
            case MPV_EVENT_FILE_LOADED: out = .loaded
            case MPV_EVENT_END_FILE:
                if let d = e.data?.assumingMemoryBound(to: mpv_event_end_file.self).pointee {
                    if d.reason == MPV_END_FILE_REASON_ERROR { out = .ended(error: String(cString: mpv_error_string(d.error))) }
                    else if d.reason == MPV_END_FILE_REASON_EOF { out = .ended(error: nil) }
                }
            case MPV_EVENT_PROPERTY_CHANGE:
                if let d = e.data?.assumingMemoryBound(to: mpv_event_property.self).pointee { out = .changed(String(cString: d.name)) }
            case MPV_EVENT_LOG_MESSAGE:
                if let d = e.data?.assumingMemoryBound(to: mpv_event_log_message.self).pointee {
                    let line = "\(String(cString: d.prefix)): \(String(cString: d.text))".trimmingCharacters(in: .newlines)
                    DispatchQueue.main.async { self.log.append(line); if self.log.count > 80 { self.log.removeFirst() } }
                }
            default: break
            }
            if let out { DispatchQueue.main.async { self.onEvent?(out) } }
        }
    }

    @discardableResult func command(_ args: String...) -> Bool {
        var c: [UnsafePointer<CChar>?] = args.map { UnsafePointer(strdup($0)) } + [nil]
        defer { c.forEach { free(UnsafeMutablePointer(mutating: $0)) } }
        return mpv_command_async(handle, 0, &c) >= 0
    }
    func set(_ name: String, _ value: String) {
        value.withCString { c in var p: UnsafePointer<CChar>? = c; mpv_set_property_async(handle, 0, name, MPV_FORMAT_STRING, &p) }
    }
    func set(_ name: String, _ value: Double) { var v = value; mpv_set_property_async(handle, 0, name, MPV_FORMAT_DOUBLE, &v) }
    func set(_ name: String, _ value: Bool) { var v: CInt = value ? 1 : 0; mpv_set_property_async(handle, 0, name, MPV_FORMAT_FLAG, &v) }
    func double(_ name: String) -> Double? { var v = 0.0; return mpv_get_property(handle, name, MPV_FORMAT_DOUBLE, &v) >= 0 ? v : nil }
    func flag(_ name: String) -> Bool { var v: CInt = 0; return mpv_get_property(handle, name, MPV_FORMAT_FLAG, &v) >= 0 && v != 0 }
    func string(_ name: String) -> String? {
        guard let s = mpv_get_property_string(handle, name) else { return nil }
        defer { mpv_free(s) }
        return String(cString: s)
    }

    struct Snapshot {
        var time = 0.0, duration = 0.0, cachedTo = 0.0
        var paused = true, waiting = false, seeking = false, ended = false, idle = false
        var tracks: [Track] = [], chapters: [Chapter] = []
        var aid = "", sid = "", width = 0, height = 0
        var stats = ""
    }
    private var polling = false

    /// Reads everything the screen needs without ever blocking the main thread.
    func snapshot(full: Bool, _ done: @escaping (Snapshot) -> Void) {
        if polling { return }
        polling = true
        events.async { [self] in
            var s = Snapshot()
            if !closed {
                s.time = double("time-pos") ?? 0
                s.duration = double("duration") ?? 0
                s.cachedTo = double("demuxer-cache-time") ?? 0
                s.paused = flag("pause"); s.waiting = flag("paused-for-cache"); s.seeking = flag("seeking")
                s.ended = flag("eof-reached"); s.idle = flag("core-idle")
                if full {
                    s.aid = string("aid") ?? ""; s.sid = string("sid") ?? ""
                    s.width = Int(double("width") ?? 0); s.height = Int(double("height") ?? 0)
                    for i in 0..<Int(double("track-list/count") ?? 0) {
                        let k = "track-list/\(i)/"
                        guard let type = string(k + "type"), type != "video", let id = string(k + "id") else { continue }
                        let parts = [string(k + "title"), string(k + "lang").map { Locale.current.localizedString(forIdentifier: $0) ?? $0 },
                                     type == "audio" ? string(k + "demux-channels") : nil, string(k + "codec")?.uppercased()].compactMap { $0 }.filter { !$0.isEmpty }
                        s.tracks.append(Track(id: id, audio: type == "audio", name: parts.isEmpty ? "Track \(id)" : parts.joined(separator: ", ")))
                    }
                    for i in 0..<Int(double("chapter-list/count") ?? 0) {
                        s.chapters.append(Chapter(id: i, time: double("chapter-list/\(i)/time") ?? 0, title: string("chapter-list/\(i)/title") ?? "Chapter \(i + 1)"))
                    }
                    let fps = double("container-fps").map { String(format: "%.3f fps", $0) } ?? ""
                    s.stats = """
                    \(s.width)×\(s.height)  \(fps)  \(string("video-codec") ?? "")
                    Decoder: \(string("hwdec-current") ?? "software")   Colour: \(string("video-params/pixelformat") ?? "") \(string("video-params/gamma") ?? "")
                    Audio: \(string("audio-codec-name") ?? "")  speed correction \(string("audio-speed-correction") ?? "none")
                    Sync: \(String(format: "%.0f ms", (double("avsync") ?? 0) * 1000))   Dropped: \(Int(double("frame-drop-count") ?? 0)) + \(Int(double("decoder-frame-drop-count") ?? 0))
                    Buffered: \(String(format: "%.0f s", max(0, s.cachedTo - s.time)))   \(String(format: "%.1f MB/s", (double("cache-speed") ?? 0) / 1_000_000))
                    """
                }
            }
            DispatchQueue.main.async { self.polling = false; done(s) }
        }
    }

    /// Shuts mpv down off the main thread. `keep` stays alive until it has finished.
    func close(keeping keep: AnyObject?) {
        onEvent = nil
        mpv_set_wakeup_callback(handle, nil, nil)
        events.async { [self] in
            closed = true
            mpv_terminate_destroy(handle)
            DispatchQueue.main.async { _ = keep }
        }
    }
}
