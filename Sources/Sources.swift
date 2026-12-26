import Foundation
import Combine
import Security

// MARK: Reading titles out of file and channel names

struct ParsedName: Equatable { var title: String; var year: Int?; var season: Int?; var episode: Int? }

func parseName(_ raw: String) -> ParsedName {
    var s = (raw as NSString).lastPathComponent
    if isVideo(s) { s = (s as NSString).deletingPathExtension }
    s = s.replacingOccurrences(of: "[._]+", with: " ", options: .regularExpression)
    let ns = s as NSString, all = NSRange(location: 0, length: ns.length)
    func find(_ p: String) -> NSTextCheckingResult? { (try? NSRegularExpression(pattern: p, options: .caseInsensitive))?.firstMatch(in: s, range: all) }
    func num(_ m: NSTextCheckingResult, _ i: Int) -> Int? { m.range(at: i).location == NSNotFound ? nil : Int(ns.substring(with: m.range(at: i))) }
    var out = ParsedName(title: s), end = ns.length
    if let m = find("\\bS(\\d{1,2}) ?E(\\d{1,3})\\b") ?? find("\\b(\\d{1,2})x(\\d{2,3})\\b") { out.season = num(m, 1); out.episode = num(m, 2); end = m.range.location }
    else if let m = find("\\bS(\\d{1,2})\\b") ?? find("\\bSeason (\\d{1,2})\\b") { out.season = num(m, 1); end = m.range.location }
    // A year counts only after the first word, so "1917" and "2012" stay titles.
    if let re = try? NSRegularExpression(pattern: "(?<=.)[ (\\[]((?:19|20)\\d{2})(?=[) \\]]|$)") {
        if let m = re.matches(in: s, range: NSRange(location: 0, length: end)).last { out.year = num(m, 1); end = min(end, m.range.location) }
    }
    if let m = find("\\b(2160p|1080p|720p|480p|4k|uhd|bluray|brrip|web-?dl|webrip|hdtv|x26[45]|hevc|remux)\\b"), m.range.location > 0 { end = min(end, m.range.location) }
    out.title = ns.substring(to: end).trimmingCharacters(in: CharacterSet(charactersIn: " -([{|"))
    if out.title.isEmpty { out.title = s }
    return out
}

func normalized(_ t: String) -> String {
    let f = t.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en")).replacingOccurrences(of: "&", with: "and")
    let k = String(f.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    return k.isEmpty ? t : k
}

// MARK: Jellyfin (the person's own media server)

enum Keychain {
    static func set(_ v: String?, _ key: String) {
        let q: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: "com.kinema.ipad", kSecAttrAccount: key]
        SecItemDelete(q as CFDictionary)
        if let v { var a = q; a[kSecValueData] = Data(v.utf8); a[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock; SecItemAdd(a as CFDictionary, nil) }
    }
    static func get(_ key: String) -> String? {
        let q: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: "com.kinema.ipad", kSecAttrAccount: key, kSecReturnData: true]
        var r: CFTypeRef?
        return SecItemCopyMatching(q as CFDictionary, &r) == errSecSuccess ? (r as? Data).map { String(decoding: $0, as: UTF8.self) } : nil
    }
}

enum Jellyfin {
    struct Item: Codable {
        var Id: String; var Name: String?; var Kind: String?; var SeriesName: String?
        var ParentIndexNumber: Int?; var IndexNumber: Int?; var ProductionYear: Int?; var ProviderIds: [String: String]?
        enum CodingKeys: String, CodingKey { case Id, Name, Kind = "Type", SeriesName, ParentIndexNumber, IndexNumber, ProductionYear, ProviderIds }
    }
    private struct Page: Codable { var Items: [Item] }
    private struct Login: Codable { struct U: Codable { var Id: String }; var AccessToken: String; var User: U }
    static var server: String { UserDefaults.standard.string(forKey: "jellyfinServer") ?? "" }
    static var user: String { UserDefaults.standard.string(forKey: "jellyfinUser") ?? "" }
    static var token: String? { Keychain.get("jellyfin") }
    static var connected: Bool { !server.isEmpty && token != nil }
    private static var device: String {
        if let d = UserDefaults.standard.string(forKey: "deviceID") { return d }
        let d = UUID().uuidString; UserDefaults.standard.set(d, forKey: "deviceID"); return d
    }
    private static func auth(_ t: String?) -> String {
        "MediaBrowser Client=\"Kinema\", Device=\"iPad\", DeviceId=\"\(device)\", Version=\"1.0\"" + (t.map { ", Token=\"\($0)\"" } ?? "")
    }
    static func signIn(_ address: String, _ name: String, _ password: String) async throws {
        var a = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if !a.contains("://") { a = (a.contains(".ts.net") ? "https://" : "http://") + a }
        while a.hasSuffix("/") { a.removeLast() }
        guard let u = URL(string: a + "/Users/AuthenticateByName") else { throw EngineError(text: "That server address isn't valid.") }
        var r = URLRequest(url: u); r.httpMethod = "POST"; r.timeoutInterval = 20
        r.setValue("application/json", forHTTPHeaderField: "Content-Type"); r.setValue(auth(nil), forHTTPHeaderField: "Authorization")
        r.httpBody = try JSONSerialization.data(withJSONObject: ["Username": name, "Pw": password])
        let (d, resp) = try await URLSession.shared.data(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw EngineError(text: code == 401 ? "Jellyfin didn't accept that name and password." : "Jellyfin error \(code)") }
        let l = try JSONDecoder().decode(Login.self, from: d)
        UserDefaults.standard.set(a, forKey: "jellyfinServer"); UserDefaults.standard.set(l.User.Id, forKey: "jellyfinUser")
        Keychain.set(l.AccessToken, "jellyfin")
    }
    static func signOut() { Keychain.set(nil, "jellyfin"); UserDefaults.standard.removeObject(forKey: "jellyfinServer") }
    static func items() async throws -> [Item] {
        guard let t = token, var c = URLComponents(string: "\(server)/Users/\(user)/Items") else { return [] }
        c.queryItems = [.init(name: "Recursive", value: "true"), .init(name: "IncludeItemTypes", value: "Movie,Episode"), .init(name: "Fields", value: "ProviderIds")]
        var r = URLRequest(url: c.url!); r.setValue(auth(t), forHTTPHeaderField: "Authorization"); r.timeoutInterval = 60
        let (d, _) = try await URLSession.shared.data(for: r)
        return try JSONDecoder().decode(Page.self, from: d).Items
    }
    static func streamURL(_ id: String) -> URL? {
        guard let t = token else { return nil }
        return URL(string: "\(server)/Videos/\(id)/stream?static=true&api_key=\(t)")
    }
}

// MARK: Everything the person has, matched against the catalogue

struct SourceEntry: Identifiable, Hashable {
    var name: ParsedName2
    var tmdb: Int?
    var item: PlayItem
    var origin: String
    var id: String { origin + item.id }
}
struct ParsedName2: Hashable { var key: String; var title: String; var year: Int?; var season: Int?; var episode: Int?
    init(_ p: ParsedName) { key = normalized(p.title); title = p.title; year = p.year; season = p.season; episode = p.episode }
}

@MainActor final class SourceIndex: ObservableObject {
    @Published private(set) var entries: [SourceEntry] = []
    @Published private(set) var problems: [String] = []
    @Published private(set) var loading = false
    private var byKey: [String: [SourceEntry]] = [:]
    private var remote: [SourceEntry] = []

    /// Fetches playlists and the media server again.
    func reload(_ library: Library) async {
        if loading { return }
        loading = true; defer { loading = false }
        var out: [SourceEntry] = [], bad: [String] = []
        for p in library.playlists {
            guard let u = URL(string: p.url) else { bad.append("\(p.name): the address isn't valid."); continue }
            do {
                let (d, _) = try await URLSession.shared.data(from: u)
                let list = await Task.detached { parseM3U(String(decoding: d, as: UTF8.self), base: u).map { ($0, ParsedName2(parseName($0.name))) } }.value
                out += list.map { c, n in SourceEntry(name: n, item: PlayItem(id: "url:" + c.url, title: c.name, poster: c.logo, source: .url(c.url)), origin: p.name) }
            } catch { bad.append("\(p.name): \(error.localizedDescription)") }
        }
        if Jellyfin.connected {
            do {
                out += try await Jellyfin.items().map { i in
                    let ep = i.Kind == "Episode"
                    let n = ParsedName(title: (ep ? i.SeriesName : i.Name) ?? "Untitled", year: ep ? nil : i.ProductionYear, season: ep ? (i.ParentIndexNumber ?? 1) : nil, episode: ep ? i.IndexNumber : nil)
                    let label = ep ? "\(n.title) S\(n.season ?? 0)E\(n.episode ?? 0) \(i.Name ?? "")" : n.title
                    return SourceEntry(name: ParsedName2(n), tmdb: ep ? nil : i.ProviderIds?["Tmdb"].flatMap(Int.init), item: PlayItem(id: "jf:" + i.Id, title: label, source: .jellyfin(i.Id)), origin: "Jellyfin")
                }
            } catch { bad.append("Jellyfin: \(error.localizedDescription)") }
        }
        remote = out; problems = bad
    }

    private struct Data1: Codable { struct T: Codable { var Files: [TorrentFile]? }; var TorrServer: T? }

    /// Joins everything together. Cheap, so it runs whenever something changes.
    func rebuild(_ library: Library, _ engine: Engine, _ downloads: Downloads) {
        var all = remote
        all += library.files.map { SourceEntry(name: ParsedName2(parseName($0)), item: PlayItem(id: "file:" + $0, title: ($0 as NSString).deletingPathExtension, source: .file($0)), origin: "This device") }
        all += downloads.items.filter { $0.state == .done }.map { SourceEntry(name: ParsedName2(parseName($0.item.title)), item: $0.item, origin: "Downloaded") }
        for t in engine.torrents {
            guard let h = t.hash else { continue }
            let files = t.file_stats ?? t.data.flatMap { try? JSONDecoder().decode(Data1.self, from: Data($0.utf8)) }?.TorrServer?.Files ?? []
            for f in files where isVideo(f.path ?? "") {
                let i = torrentItem(t, h, f)
                all.append(SourceEntry(name: ParsedName2(parseName(f.path ?? "")), item: i, origin: "Torrent"))
            }
        }
        entries = all
        byKey = Dictionary(grouping: all, by: \.name.key)
    }

    func matches(_ t: Title) -> [SourceEntry] {
        let keys = Set([t.title, t.name, t.original_title, t.original_name].compactMap { $0 }.map(normalized))
        let year = Int(t.year)
        var hit = keys.flatMap { byKey[$0] ?? [] }.filter { e in
            if t.isShow { return e.name.season != nil }
            if e.name.season != nil { return false }
            guard let a = e.name.year, let b = year else { return true }
            return abs(a - b) <= 1
        }
        if !t.isShow { hit += entries.filter { $0.tmdb == t.id } }
        var seen = Set<String>()
        return hit.filter { seen.insert($0.id).inserted }
            .sorted { ($0.name.season ?? 0, $0.name.episode ?? 0, $0.origin) < ($1.name.season ?? 0, $1.name.episode ?? 0, $1.origin) }
    }

    /// One entry per distinct title, for looking up posters and ratings.
    var titles: [ParsedName2] {
        var seen = Set<String>()
        return entries.map(\.name).filter { seen.insert($0.key + ($0.season == nil ? "m" : "s")).inserted }
    }
}

func torrentItem(_ t: Torrent, _ hash: String, _ f: TorrentFile) -> PlayItem {
    let name = ((f.path ?? "") as NSString).lastPathComponent
    return PlayItem(id: "torrent:\(hash):\(f.id ?? 1)", title: (name as NSString).deletingPathExtension, poster: t.poster,
                    source: .torrent(hash: hash, index: f.id ?? 1, name: name))
}
