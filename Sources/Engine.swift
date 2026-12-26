import Foundation
import Combine
import TorrServerKit

struct TorrentFile: Codable, Hashable, Identifiable {
    var id: Int?
    var path: String?
    var length: Int64?
}

struct Torrent: Codable, Hashable, Identifiable {
    var title: String?
    var name: String?
    var poster: String?
    var hash: String?
    var stat_string: String?
    var data: String?
    var torrent_size: Int64?
    var download_speed: Double?
    var active_peers: Int?
    var file_stats: [TorrentFile]?
    var id: String { hash ?? title ?? "" }
    var display: String {
        if let t = title, !t.isEmpty { return t }
        return name ?? hash ?? "Torrent"
    }
}

struct EngineError: LocalizedError {
    let text: String
    var errorDescription: String? { text }
}

/// TorrServer: on the PC when an address is set, otherwise inside this app.
@MainActor final class Engine: ObservableObject {
    enum Status: Equatable { case starting, ready, failed(String) }
    @Published var status: Status = .starting
    @Published var torrents: [Torrent] = []
    /// Set for this launch when the PC can't be reached and the person chooses the iPad instead.
    @Published var ignorePC = false
    static let port = 8090
    static let local = URL(string: "http://127.0.0.1:\(port)")!
    private var busy = false
    private static let folder = support.appendingPathComponent("TorrServer", isDirectory: true)

    static func parse(_ text: String) -> URL? {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if !s.contains("://") { s = (s.lowercased().contains(".ts.net") ? "https://" : "http://") + s }
        guard var c = URLComponents(string: s), let h = c.host, !h.isEmpty, c.scheme == "http" || c.scheme == "https" else { return nil }
        if c.port == nil && c.scheme == "http" { c.port = 8090 }
        while c.path.hasSuffix("/") { c.path.removeLast() }
        c.query = nil; c.fragment = nil
        return c.url
    }
    var pc: URL? { Self.parse(UserDefaults.standard.string(forKey: "pcAddress") ?? "") }
    var onPC: Bool { pc != nil && !ignorePC }
    var base: URL { onPC ? pc! : Self.local }

    private func alive(_ b: URL) async -> Bool {
        var r = URLRequest(url: b.appendingPathComponent("echo"))
        r.timeoutInterval = b == Self.local ? 2 : 10   // Tailscale can need a moment to connect
        guard let (d, resp) = try? await URLSession.shared.data(for: r) else { return false }
        return (resp as? HTTPURLResponse)?.statusCode == 200 && d.count < 100
    }

    func ensureRunning() async {
        if busy { return }
        busy = true; defer { busy = false }
        let b = base
        if await alive(b) { status = .ready; await refresh(); return }
        status = .starting; torrents = []
        if onPC {
            status = .failed("Can't reach your PC at \(b.absoluteString). Check that the PC is on, Kinema PC Server is running and Tailscale is connected on both devices.")
            return
        }
        let message = await startLocal()
        if message.isEmpty { status = .ready; await refresh() } else { status = .failed(message) }
    }

    private func startLocal() async -> String {
        var dir = Self.folder
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var v = URLResourceValues(); v.isExcludedFromBackup = true
        try? dir.setResourceValues(v)
        let path = dir.path, port = Self.port
        let message = await Task.detached { () -> String in
            if TorrserverkitIsRunning() { _ = TorrserverkitStopServer() }
            return TorrserverkitStartServer(port, path)
        }.value
        if !message.isEmpty { return message }
        for _ in 0..<40 {
            if await alive(Self.local) { return "" }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return "The torrent engine didn't answer."
    }

    private func post(_ body: [String: Any], to b: URL? = nil) async throws -> Data {
        var r = URLRequest(url: (b ?? base).appendingPathComponent("torrents"))
        r.httpMethod = "POST"
        r.timeoutInterval = 45
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONSerialization.data(withJSONObject: body)
        return try await send(r)
    }

    private func send(_ r: URLRequest) async throws -> Data {
        let (d, resp) = try await URLSession.shared.data(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            let m = (try? JSONSerialization.jsonObject(with: d) as? [String: Any])?["error"] as? String
            throw EngineError(text: m ?? "TorrServer error \(code)")
        }
        return d
    }

    func refresh() async {
        if let d = try? await post(["action": "list"]), let t = try? JSONDecoder().decode([Torrent].self, from: d) { torrents = t }
    }

    func add(link: String, title: String? = nil, poster: String? = nil) async throws {
        var b: [String: Any] = ["action": "add", "link": link, "save_to_db": true]
        if let title { b["title"] = title }
        if let poster { b["poster"] = poster }
        _ = try await post(b)
        await refresh()
    }

    func add(file: URL) async throws {
        let ok = file.startAccessingSecurityScopedResource()
        defer { if ok { file.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: file)
        let b = "kinema-\(UUID().uuidString)"
        var body = Data()
        body.append(Data("--\(b)\r\nContent-Disposition: form-data; name=\"save\"\r\n\r\ntrue\r\n".utf8))
        body.append(Data("--\(b)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"upload.torrent\"\r\nContent-Type: application/x-bittorrent\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(b)--\r\n".utf8))
        var r = URLRequest(url: base.appendingPathComponent("torrent/upload"))
        r.httpMethod = "POST"
        r.setValue("multipart/form-data; boundary=\(b)", forHTTPHeaderField: "Content-Type")
        r.httpBody = body
        _ = try await send(r)
        await refresh()
    }

    func remove(_ hash: String) async {
        _ = try? await post(["action": "rem", "hash": hash])
        await refresh()
    }

    func details(_ hash: String) async throws -> Torrent {
        try JSONDecoder().decode(Torrent.self, from: try await post(["action": "get", "hash": hash]))
    }

    #if targetEnvironment(simulator)
    /// What iOS effectively does to the engine when the app sleeps.
    func simulateSleep() async { _ = await Task.detached { TorrserverkitStopServer() }.value }
    #endif

    /// Removes every torrent and its data from the PC server and from this device.
    /// Returns what couldn't be cleared, or nil when everything went.
    func wipe() async -> String? {
        var problem: String?
        if let pc {
            do {
                _ = try await post(["action": "wipe"], to: pc)
                let left = try JSONDecoder().decode([Torrent].self, from: try await post(["action": "list"], to: pc))
                if !left.isEmpty { problem = "\(left.count) torrents are still on your PC. Try again in a moment." }
            } catch { problem = "Your PC couldn't be reached, so its torrents are still there. This device was cleared." }
        }
        while busy { try? await Task.sleep(for: .milliseconds(100)) }
        busy = true
        // The engine on this device only needs waking if it ever held anything.
        if FileManager.default.fileExists(atPath: Self.folder.path) {
            var up = await alive(Self.local)
            if !up { up = await startLocal().isEmpty }
            if up, (try? await post(["action": "wipe"], to: Self.local)) != nil {} else { problem = (problem ?? "") + " Torrents on this device couldn't be cleared. Restart Kinema and try again." }
        }
        busy = false
        torrents = []
        await ensureRunning()
        return problem
    }

    /// The address the player should open for an item.
    func playURL(_ s: Source) -> URL? {
        switch s {
        case .file(let n): return documents.appendingPathComponent(n)
        case .url(let u): return URL(string: u) ?? u.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap { URL(string: $0) }
        case .jellyfin(let id): return Jellyfin.streamURL(id)
        case .torrent(let hash, let index, let name):
            // "?" and "#" in file names must not end the address early.
            let file = (name as NSString).lastPathComponent.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? "video.mkv"
            return URL(string: "\(base.absoluteString)/stream/\(file)?link=\(hash)&index=\(index)&play")
        }
    }
}
