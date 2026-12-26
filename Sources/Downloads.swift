import Foundation
import Combine
import UIKit
import CryptoKit

struct Download: Codable, Identifiable, Hashable {
    enum State: String, Codable { case running, paused, done, failed }
    var item: PlayItem
    var file: String                 // name inside the Downloads folder
    var state: State = .running
    var received: Int64 = 0
    var total: Int64 = 0
    var error: String?
    var id: String { item.id }
    var progress: Double { state == .done ? 1 : total > 0 ? min(Double(received) / Double(total), 1) : 0 }
}

/// Saves videos to this device for watching without a connection.
///
/// From the PC or the web, iOS carries on downloading while Kinema is closed. When the
/// torrent runs on this device, Kinema has to stay open, because iOS stops its engine otherwise.
final class Downloads: NSObject, ObservableObject, URLSessionDownloadDelegate, @unchecked Sendable {
    @MainActor @Published private(set) var items: [Download] = []
    @MainActor private var sizes: [String: Int64] = [:]
    static let folder: URL = {
        var u = support.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        var v = URLResourceValues(); v.isExcludedFromBackup = true
        try? u.setResourceValues(v)
        return u
    }()
    static var backgroundDone: (() -> Void)?
    private static let store = support.appendingPathComponent("downloads.json")
    private static func resumeFile(_ id: String) -> URL { support.appendingPathComponent("resume-" + SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()) }

    private lazy var background: URLSession = {
        let c = URLSessionConfiguration.background(withIdentifier: "com.kinema.ipad.downloads")
        c.isDiscretionary = false; c.sessionSendsLaunchEvents = true
        c.timeoutIntervalForRequest = 600; c.timeoutIntervalForResource = 7 * 24 * 3600
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()
    private lazy var foreground: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 600; c.timeoutIntervalForResource = 7 * 24 * 3600
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()

    @MainActor override init() {
        super.init()
        if let d = try? Data(contentsOf: Self.store), let l = try? JSONDecoder().decode([Download].self, from: d) { items = l }
        for i in items.indices where items[i].state == .done && !FileManager.default.fileExists(atPath: Self.folder.appendingPathComponent(items[i].file).path) {
            items[i].state = .failed; items[i].error = "The file is missing."
        }
        // Reconnect to downloads iOS kept running; anything else that was running is now paused.
        background.getAllTasks { tasks in
            let live = Set(tasks.compactMap(\.taskDescription))
            DispatchQueue.main.async { MainActor.assumeIsolated {
                for i in self.items.indices where self.items[i].state == .running && !live.contains(self.items[i].id) { self.items[i].state = .paused }
            } }
        }
    }

    @MainActor private func save() { if let d = try? JSONEncoder().encode(items) { try? d.write(to: Self.store, options: .atomic) } }
    @MainActor func find(_ id: String) -> Download? { items.first { $0.id == id } }
    @MainActor func localURL(_ id: String) -> URL? {
        guard let d = find(id), d.state == .done else { return nil }
        let u = Self.folder.appendingPathComponent(d.file)
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }
    @MainActor var usedBytes: Int64 { items.reduce(0) { $0 + ($1.state == .done ? $1.total : 0) } }
    @MainActor private func keepAwake() {
        if items.contains(where: { $0.state == .running && isLocal($0) }) { UIApplication.shared.isIdleTimerDisabled = true }
    }
    @MainActor private func isLocal(_ d: Download) -> Bool { localRunning.contains(d.id) }
    @MainActor private var localRunning = Set<String>()

    @MainActor func start(_ item: PlayItem, url: URL?) {
        if let d = find(item.id), d.state == .running || d.state == .done { return }
        guard let url, url.scheme == "http" || url.scheme == "https" else { return }
        if url.pathExtension.lowercased().hasPrefix("m3u") {
            update(item, state: .failed, error: "Live and segmented streams can't be saved."); return
        }
        var ext = (url.path as NSString).pathExtension.lowercased()
        if case .torrent(_, _, let n) = item.source { ext = (n as NSString).pathExtension.lowercased() }
        if !videoExtensions.contains(ext) { ext = "mkv" }
        let old = find(item.id)
        let d = Download(item: item, file: old?.file ?? UUID().uuidString + "." + ext, received: old?.received ?? 0, total: old?.total ?? 0)
        items.removeAll { $0.id == item.id }
        items.insert(d, at: 0)
        let local = url.host == "127.0.0.1"
        let s = local ? foreground : background
        let rf = Self.resumeFile(item.id)
        let task: URLSessionDownloadTask
        if let data = try? Data(contentsOf: rf) { task = s.downloadTask(withResumeData: data) } else { task = s.downloadTask(with: url) }
        try? FileManager.default.removeItem(at: rf)
        task.taskDescription = item.id
        if local { localRunning.insert(item.id) }
        task.resume()
        save(); keepAwake()
    }
    @MainActor private func update(_ item: PlayItem, state: Download.State, error: String?) {
        items.removeAll { $0.id == item.id }
        items.insert(Download(item: item, file: "", state: state, error: error), at: 0); save()
    }

    @MainActor func pause(_ id: String) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].state = .paused; save()
        each(id) { t in t.cancel { data in if let data { try? data.write(to: Self.resumeFile(id)) } } }
    }

    @MainActor func remove(_ id: String) {
        if let d = find(id), !d.file.isEmpty { try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(d.file)) }
        items.removeAll { $0.id == id }; save()
        each(id) { $0.cancel() }
        try? FileManager.default.removeItem(at: Self.resumeFile(id))
    }

    @MainActor func removeAll() {
        items = []; localRunning = []; save()
        for s in [background, foreground] { s.getAllTasks { $0.forEach { $0.cancel() } } }
        let fm = FileManager.default
        for f in (try? fm.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: nil)) ?? [] { try? fm.removeItem(at: f) }
        for f in (try? fm.contentsOfDirectory(at: support, includingPropertiesForKeys: nil)) ?? [] where f.lastPathComponent.hasPrefix("resume-") { try? fm.removeItem(at: f) }
        for f in (try? fm.contentsOfDirectory(at: fm.temporaryDirectory, includingPropertiesForKeys: nil)) ?? [] { try? fm.removeItem(at: f) }
        URLCache.shared.removeAllCachedResponses()
    }

    private func each(_ id: String, _ f: @escaping (URLSessionDownloadTask) -> Void) {
        for s in [background, foreground] {
            s.getAllTasks { $0.forEach { if $0.taskDescription == id, let t = $0 as? URLSessionDownloadTask { f(t) } } }
        }
    }

    // MARK: URLSession (background threads)

    func urlSession(_ s: URLSession, downloadTask t: URLSessionDownloadTask, didWriteData: Int64, totalBytesWritten n: Int64, totalBytesExpectedToWrite e: Int64) {
        guard let id = t.taskDescription else { return }
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock(); let due = now - (last[id] ?? 0) > 0.5; if due { last[id] = now }; lock.unlock()
        guard due else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated {
            guard let i = self.items.firstIndex(where: { $0.id == id }), self.items[i].state == .running else { return }
            self.items[i].received = n
            if e > 0 { self.items[i].total = e }
        } }
    }
    private let lock = NSLock()
    private var last: [String: Double] = [:]

    func urlSession(_ s: URLSession, downloadTask t: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let id = t.taskDescription else { return }
        let code = (t.response as? HTTPURLResponse)?.statusCode ?? 0
        let size = (try? FileManager.default.attributesOfItem(atPath: location.path)[.size] as? Int64) ?? 0
        // The file has to be moved before this returns, and items live on the main thread.
        let hold = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.moveItem(at: location, to: hold)
        DispatchQueue.main.async { MainActor.assumeIsolated {
            defer { try? FileManager.default.removeItem(at: hold) }
            guard let i = self.items.firstIndex(where: { $0.id == id }) else { return }
            self.localRunning.remove(id)
            let expected = self.items[i].total
            guard code == 200 || code == 206, size > 0, expected <= 0 || size >= expected else {
                self.items[i].state = .failed
                self.items[i].error = code == 200 || code == 206 ? "The download stopped early." : "The server answered with error \(code)."
                self.save(); return
            }
            let to = Self.folder.appendingPathComponent(self.items[i].file)
            try? FileManager.default.removeItem(at: to)
            do {
                try FileManager.default.moveItem(at: hold, to: to)
                self.items[i].state = .done; self.items[i].total = size; self.items[i].received = size; self.items[i].error = nil
            } catch { self.items[i].state = .failed; self.items[i].error = error.localizedDescription }
            self.save()
        } }
    }

    func urlSession(_ s: URLSession, task t: URLSessionTask, didCompleteWithError error: Error?) {
        guard let id = t.taskDescription, let error = error as NSError? else { return }
        if let data = error.userInfo[NSURLSessionDownloadTaskResumeData] as? Data { try? data.write(to: Self.resumeFile(id)) }
        DispatchQueue.main.async { MainActor.assumeIsolated {
            guard let i = self.items.firstIndex(where: { $0.id == id }), self.items[i].state == .running else { return }
            self.localRunning.remove(id)
            self.items[i].state = .failed
            self.items[i].error = error.localizedDescription
            self.save()
        } }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession s: URLSession) {
        DispatchQueue.main.async { Self.backgroundDone?(); Self.backgroundDone = nil }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ a: UIApplication, handleEventsForBackgroundURLSession id: String, completionHandler: @escaping () -> Void) {
        Downloads.backgroundDone = completionHandler
    }
}
