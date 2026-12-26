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

/// TorrServer, running inside the app or on a computer of yours.
@MainActor final class Engine: ObservableObject {
    enum Status: Equatable { case starting, ready, failed(String) }
    @Published var status: Status = .starting
    @Published var torrents: [Torrent] = []
    static let port = 8090
    private var busy = false

    var useRemote: Bool { UserDefaults.standard.bool(forKey: "useRemote") }

    var base: URL {
        if useRemote {
            var s = (UserDefaults.standard.string(forKey: "remoteAddress") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !s.contains("://") { s = "http://" + s }
            if var c = URLComponents(string: s), c.host?.isEmpty == false {
                if c.port == nil && c.scheme == "http" { c.port = 8090 }
                c.path = ""
                if let u = c.url { return u }
            }
        }
        return URL(string: "http://127.0.0.1:\(Self.port)")!
    }

    private func alive() async -> Bool {
        var r = URLRequest(url: base.appendingPathComponent("echo"))
        r.timeoutInterval = 3
        guard let (_, resp) = try? await URLSession.shared.data(for: r) else { return false }
        return (resp as? HTTPURLResponse)?.statusCode == 200
    }

    func ensureRunning() async {
        if busy { return }
        busy = true; defer { busy = false }
        if await alive() { status = .ready; await refresh(); return }
        status = .starting
        if useRemote { status = .failed("Can't reach TorrServer at \(base.absoluteString)"); return }
        var dir = support.appendingPathComponent("TorrServer", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var v = URLResourceValues(); v.isExcludedFromBackup = true
        try? dir.setResourceValues(v)
        let path = dir.path, port = Self.port
        let message = await Task.detached { () -> String in
            if TorrserverkitIsRunning() { _ = TorrserverkitStopServer() }
            return TorrserverkitStartServer(port, path)
        }.value
        for _ in 0..<20 where message.isEmpty {
            if await alive() { status = .ready; await refresh(); return }
            try? await Task.sleep(for: .milliseconds(250))
        }
        status = .failed(message.isEmpty ? "TorrServer didn't answer." : message)
    }

    private func post(_ body: [String: Any]) async throws -> Data {
        var r = URLRequest(url: base.appendingPathComponent("torrents"))
        r.httpMethod = "POST"
        r.timeoutInterval = 30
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

    func add(link: String) async throws {
        _ = try await post(["action": "add", "link": link, "save_to_db": true])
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

    /// The address VLC should open for an item.
    func playURL(_ s: Source) -> URL? {
        switch s {
        case .file(let n): return documents.appendingPathComponent(n)
        case .url(let u): return URL(string: u) ?? u.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap { URL(string: $0) }
        case .torrent(let hash, let index, let name):
            let file = (name as NSString).lastPathComponent
            var c = URLComponents(url: base.appendingPathComponent("stream").appendingPathComponent(file), resolvingAgainstBaseURL: false)
            c?.queryItems = [.init(name: "link", value: hash), .init(name: "index", value: String(index)), .init(name: "play", value: nil)]
            return c?.url
        }
    }
}
