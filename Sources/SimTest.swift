#if targetEnvironment(simulator)
import SwiftUI

/// Runs the app's real features end to end in the iPad simulator. Never part of the iPad build.
@MainActor struct SimTest {
    let library: Library, engine: Engine, router: Router, downloads: Downloads, index: SourceIndex
    init(_ l: Library, _ e: Engine, _ r: Router, _ d: Downloads, _ i: SourceIndex) { library = l; engine = e; router = r; downloads = d; index = i }
    static weak var player: PlayerModel?

    private func say(_ s: String) {
        print("KTEST", s)
        let u = documents.appendingPathComponent("report.txt")
        let old = (try? String(contentsOf: u, encoding: .utf8)) ?? ""
        try? (old + s + "\n").write(to: u, atomically: true, encoding: .utf8)
    }
    private func check(_ name: String, _ ok: Bool, _ more: String = "") { say((ok ? "PASS " : "FAIL ") + name + (more.isEmpty ? "" : "  [\(more)]")) }
    /// Asks the test script for a screenshot and waits until it's taken.
    private func shot(_ n: String) async {
        say("SHOT \(n)")
        let count = ((try? String(contentsOf: documents.appendingPathComponent("report.txt"), encoding: .utf8)) ?? "").components(separatedBy: "SHOT ").count - 1
        _ = await until(40) { FileManager.default.fileExists(atPath: documents.appendingPathComponent("shot\(count)").path) }
    }
    private func wait(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
    private func until(_ s: Double, _ f: () -> Bool) async -> Bool {
        for _ in 0..<Int(s * 5) { if f() { return true }; await wait(0.2) }
        return f()
    }

    private func watch(_ name: String, _ item: PlayItem, seconds: Double = 8) async {
        router.play(item)
        let ok = await until(40) { (Self.player?.time ?? 0) > 1 && Self.player?.buffering == false }
        guard let p = Self.player else { check(name + " opens", false, "no player"); return }
        check(name + " starts", ok, p.failure ?? "t=\(p.time)")
        let t0 = p.time, c0 = p.core?.double("audio-pts") ?? 0, w0 = Date()
        await wait(seconds)
        let wall = Date().timeIntervalSince(w0), moved = p.time - t0, audio = (p.core?.double("audio-pts") ?? 0) - c0
        check(name + " plays at normal speed", abs(moved / wall - 1) < 0.12, String(format: "video %.2fx", moved / wall))
        if c0 > 0 { check(name + " sound at normal speed", abs(audio / wall - 1) < 0.12, String(format: "audio %.2fx", audio / wall)) }
        await shot(name)
        say(p.stats.replacingOccurrences(of: "\n", with: " | "))
        for l in p.core?.log ?? [] { say("  log " + l) }
    }
    private func stop() async { router.playing = nil; await wait(2) }

    func run() async {
        try? FileManager.default.removeItem(at: documents.appendingPathComponent("report.txt"))
        let d = UserDefaults.standard
        let torrent = documents.appendingPathComponent("test.torrent")
        d.set(true, forKey: "smooth"); d.set(true, forKey: "showStats"); d.removeObject(forKey: "pcAddress"); d.set(false, forKey: "autoNext")

        await engine.ensureRunning(); check("engine starts", engine.status == .ready, "\(engine.status)")
        if ProcessInfo.processInfo.environment["KINEMA_TEST"] == "engine" {
            for i in 1...3 { say("sleep \(i)"); await engine.simulateSleep(); say("stopped \(i)"); await engine.ensureRunning(); check("engine restarts after sleep \(i)", engine.status == .ready, "\(engine.status)") }
            say("DONE"); return
        }

        // Names
        for (n, t, y, s, e) in [("Big.Buck.Bunny.2008.1080p.mkv", "Big Buck Bunny", 2008, nil, nil), ("1917 (2019).mkv", "1917", 2019, nil, nil),
                                ("My Show S02E05 720p.mkv", "My Show", nil, 2, 5), ("2012.mkv", "2012", nil, nil, nil)] as [(String, String, Int?, Int?, Int?)] {
            check("name \(n)", parseName(n) == ParsedName(title: t, year: y, season: s, episode: e), "\(parseName(n))")
        }
        check("address tailscale", Engine.parse("pc.tail1.ts.net:8443")?.absoluteString == "https://pc.tail1.ts.net:8443")
        check("address lan", Engine.parse("192.168.1.5")?.absoluteString == "http://192.168.1.5:8090")

        // Local files
        library.refreshFiles()
        d.set(true, forKey: "softwareVideo")   // the simulator has no real GPU for video
        for f in ["Sample.2008.mkv", "HDR.mkv"] { await watch(f, PlayItem(id: "file:" + f, title: f, source: .file(f))); 
            if f.hasPrefix("Sample"), let p = Self.player {
                let c = p.renderer?.counts ?? (0, 0, 0)
                check("smooth motion makes frames", p.smoothActive && c.2 > 40, "\(c)")
                p.seek(to: 40); let ok = await until(15) { p.time > 41 && p.time < 50 }
                check("seek", ok, "t=\(p.time)")
                p.choose(subtitle: "1"); await wait(2)
                say("subtitle: sid=\(p.core?.string("sid") ?? "?") text=\(p.core?.string("sub-text") ?? "none") visible=\(p.core?.string("sub-visibility") ?? "?")")
                check("subtitle has text", p.core?.string("sub-text")?.contains("sharp") == true)
                await shot("subtitles")
                p.toggle(); await wait(1); let a = p.time; await wait(1.5); check("pause", abs(p.time - a) < 0.1)
                p.toggle(); await wait(1.5); check("resume", p.time > a + 0.5)
                d.set(false, forKey: "smooth"); p.restart()
                let ok2 = await until(25) { p.time > a + 3 && !p.buffering }
                check("smooth off continues at same spot", ok2 && !p.smoothActive, "t=\(p.time) \(p.failure ?? "")"); await shot("direct")
                for l in p.core?.log ?? [] { say("  log " + l) }
                d.set(true, forKey: "smooth")
            }
            await stop() }

        d.removeObject(forKey: "softwareVideo")
        await watch("GPU drawing", PlayItem(id: "file:Sample.2008.mkv", title: "Sample", source: .file("Sample.2008.mkv")), seconds: 2); await stop()
        d.set(true, forKey: "softwareVideo")

        // Torrent on this device, then on the "PC"
        for pc in [false, true] {
            let who = pc ? "PC" : "iPad"
            if pc { d.set("http://127.0.0.1:8095", forKey: "pcAddress") }
            await engine.ensureRunning()
            check("\(who) engine ready", engine.status == .ready && engine.onPC == pc, "\(engine.status)")
            do { try await engine.add(file: torrent) } catch { check("\(who) add torrent", false, error.localizedDescription) }
            check("\(who) torrent listed", engine.torrents.count == 1)
            guard let t = engine.torrents.first, let h = t.hash else { continue }
            var file: TorrentFile?
            for _ in 0..<20 { if let f = try? await engine.details(h).file_stats?.first(where: { isVideo($0.path ?? "") }) { file = f; break }; await wait(1) }
            guard let f = file else { check("\(who) file list", false); continue }
            let item = torrentItem(t, h, f)
            await watch("\(who) torrent", item, seconds: 5)
            Self.player?.seek(to: 60); let ok = await until(20) { (Self.player?.time ?? 0) > 61 }
            check("\(who) skip ahead in torrent", ok, "t=\(Self.player?.time ?? 0)")
            await stop()
            index.rebuild(library, engine, downloads)
            check("\(who) torrent matched to catalogue", !index.matches(Title(id: 1, title: "Kinema Test", release_date: "2024-01-01", media_type: "movie")).isEmpty)
            downloads.remove(item.id)
            downloads.start(item, url: engine.playURL(item.source))
            _ = await until(60) { downloads.find(item.id)?.state != .running }
            let g = downloads.find(item.id)
            check("\(who) download finishes", g?.state == .done && g?.total == f.length, "\(String(describing: g?.state)) \(g?.total ?? 0)/\(f.length ?? 0) \(g?.error ?? "")")
            check("\(who) download plays offline", downloads.localURL(item.id) != nil)
        }
        if let i = downloads.items.first { await watch("offline copy", i.item, seconds: 3); await stop() }
        router.tab = .library; await wait(2); await shot("library")
        router.tab = .torrents; await wait(2); await shot("torrents")
        router.tab = .sources; await wait(2); await shot("sources")
        router.tab = .discover; await wait(2); await shot("discover")
        router.tab = .settings; await wait(2); await shot("settings")

        downloads.removeAll()
        let problem = await engine.wipe()
        check("delete everything", problem == nil && engine.torrents.isEmpty && downloads.items.isEmpty, problem ?? "")
        let left = (try? FileManager.default.contentsOfDirectory(atPath: Downloads.folder.path))?.count ?? 0
        check("no download files left", left == 0, "\(left)")
        d.removeObject(forKey: "pcAddress"); await engine.ensureRunning()
        check("iPad torrents gone too", engine.status == .ready && engine.torrents.isEmpty)
        for i in 1...3 { say("sleep \(i)"); await engine.simulateSleep(); say("stopped \(i)"); await engine.ensureRunning(); check("engine restarts after sleep \(i)", engine.status == .ready, "\(engine.status)") }
        d.set("http://127.0.0.1:9", forKey: "pcAddress"); await engine.ensureRunning()
        if case .failed = engine.status { check("PC off gives a message", true) } else { check("PC off gives a message", false) }
        d.removeObject(forKey: "pcAddress")
        say("DONE")
    }
}
#endif
