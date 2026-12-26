import Foundation
import Combine

enum Source: Codable, Hashable {
    case file(String)                                   // name inside Documents
    case url(String)
    case torrent(hash: String, index: Int, name: String)
    case jellyfin(String)
}

struct PlayItem: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    var poster: String?
    var source: Source
    var position: Double = 0     // seconds
    var duration: Double = 0
    var lastPlayed = Date()
    var progress: Double { duration > 0 ? min(position / duration, 1) : 0 }
}

struct Playlist: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var url: String
}

let videoExtensions: Set<String> = ["mkv", "mp4", "m4v", "mov", "avi", "ts", "m2ts", "webm", "wmv", "flv", "mpg", "mpeg", "ogv", "3gp", "vob"]
func isVideo(_ path: String) -> Bool { videoExtensions.contains((path as NSString).pathExtension.lowercased()) }
var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }
var support: URL {
    let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}

@MainActor final class Library: ObservableObject {
    @Published var recent: [PlayItem] = []
    @Published var playlists: [Playlist] = []
    @Published var files: [String] = []

    private struct Store: Codable { var recent: [PlayItem]; var playlists: [Playlist] }
    private let path = support.appendingPathComponent("library.json")

    init() {
        if let d = try? Data(contentsOf: path), let s = try? JSONDecoder().decode(Store.self, from: d) {
            recent = s.recent; playlists = s.playlists
        }
        refreshFiles()
    }

    func save() {
        if let d = try? JSONEncoder().encode(Store(recent: recent, playlists: playlists)) { try? d.write(to: path, options: .atomic) }
    }

    func refreshFiles() {
        let all = (try? FileManager.default.contentsOfDirectory(atPath: documents.path)) ?? []
        files = all.filter(isVideo).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    func importFile(_ url: URL) async -> String? {
        let ok = url.startAccessingSecurityScopedResource()
        defer { if ok { url.stopAccessingSecurityScopedResource() } }
        let to = documents.appendingPathComponent(url.lastPathComponent)
        if FileManager.default.fileExists(atPath: to.path) { return "A video with that name is already here." }
        let error = await Task.detached { () -> String? in
            do { try FileManager.default.copyItem(at: url, to: to); return nil } catch { return error.localizedDescription }
        }.value
        refreshFiles()
        return error
    }

    func deleteFile(_ name: String) {
        try? FileManager.default.removeItem(at: documents.appendingPathComponent(name))
        recent.removeAll { $0.id == "file:" + name }
        refreshFiles(); save()
    }

    /// Where this item was left off, or 0 if it was finished.
    func resumePoint(_ id: String) -> Double {
        guard let r = recent.first(where: { $0.id == id }), r.progress < 0.95 else { return 0 }
        return r.position
    }

    func update(_ item: PlayItem, position: Double, duration: Double) {
        var i = item
        i.position = position; i.duration = duration; i.lastPlayed = Date()
        recent.removeAll { $0.id == i.id }
        recent.insert(i, at: 0)
        if recent.count > 200 { recent.removeLast(recent.count - 200) }
    }

    /// Torrent entries can't be played once their torrents are deleted.
    func forgetTorrents() {
        recent.removeAll { if case .torrent = $0.source { return true } else { return false } }
        save()
    }

    func forget(_ id: String) { recent.removeAll { $0.id == id }; save() }
}
