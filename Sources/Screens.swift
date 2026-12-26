import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    @EnvironmentObject var library: Library
    @EnvironmentObject var router: Router
    @State private var importing = false
    @State private var linking = false
    @State private var link = ""
    @State private var message: String?
    private var unfinished: [PlayItem] { library.recent.filter { $0.progress < 0.95 } }

    var body: some View {
        NavigationStack {
            List {
                if unfinished.isEmpty && library.files.isEmpty {
                    ContentUnavailableView("Nothing here yet", systemImage: "film.stack",
                                           description: Text("Add a video file or link with +, or add a torrent in the Torrents tab."))
                        .listRowBackground(Color.clear)
                }
                if !unfinished.isEmpty {
                    Section("Continue watching") {
                        ForEach(unfinished) { i in
                            Button { router.playing = i } label: { RecentRow(item: i) }.buttonStyle(.plain)
                                .swipeActions { Button("Remove", role: .destructive) { library.forget(i.id) } }
                        }
                    }
                }
                if !library.files.isEmpty {
                    Section("On this iPad") {
                        ForEach(library.files, id: \.self) { f in
                            Button { router.playing = PlayItem(id: "file:" + f, title: (f as NSString).deletingPathExtension, source: .file(f)) } label: {
                                Label(f, systemImage: "play.rectangle").lineLimit(2)
                            }.buttonStyle(.plain)
                            .swipeActions { Button("Delete", role: .destructive) { library.deleteFile(f) } }
                        }
                    }
                }
            }
            .navigationTitle("Kinema")
            .refreshable { library.refreshFiles() }
            .onAppear { library.refreshFiles() }
            .toolbar {
                Menu {
                    Button("Add video file", systemImage: "folder") { importing = true }
                    Button("Open link", systemImage: "link") { linking = true }
                } label: { Label("Add", systemImage: "plus") }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.movie, .video, .data], allowsMultipleSelection: true) { r in
                guard let urls = try? r.get() else { return }
                Task {
                    for u in urls {
                        if !isVideo(u.path) { message = "\(u.lastPathComponent) isn't a video Kinema knows." }
                        else if let e = await library.importFile(u) { message = e }
                    }
                }
            }
            .alert("Open link", isPresented: $linking) {
                TextField("https://…", text: $link).textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("Play") {
                    let l = link.trimmingCharacters(in: .whitespacesAndNewlines); link = ""
                    if l.hasPrefix("magnet:") { router.pendingMagnet = l; router.tab = .torrents }
                    else if let u = URL(string: l), u.scheme != nil {
                        router.playing = PlayItem(id: "url:" + l, title: u.lastPathComponent.isEmpty ? l : u.lastPathComponent, source: .url(l))
                    } else { message = "That doesn't look like a link." }
                }
                Button("Cancel", role: .cancel) { link = "" }
            }
            .notice($message)
        }
    }
}

struct RecentRow: View {
    let item: PlayItem
    var body: some View {
        HStack(spacing: 14) {
            Poster(url: item.poster)
            VStack(alignment: .leading, spacing: 6) {
                Text(item.title).lineLimit(2)
                ProgressView(value: item.progress)
                Text("\(clock(item.position)) of \(clock(item.duration))").font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
        }.contentShape(Rectangle())
    }
}

struct Poster: View {
    let url: String?
    var body: some View {
        AsyncImage(url: url.flatMap { URL(string: $0) }) { $0.resizable().scaledToFill() } placeholder: {
            ZStack { Color.white.opacity(0.08); Image(systemName: "film").foregroundStyle(.secondary) }
        }
        .frame(width: 50, height: 74).clipShape(RoundedRectangle(cornerRadius: 6))
        .accessibilityHidden(true)
    }
}

struct TorrentsView: View {
    @EnvironmentObject var engine: Engine
    @EnvironmentObject var router: Router
    @State private var adding = false
    @State private var importing = false
    @State private var link = ""
    @State private var message: String?

    var body: some View {
        NavigationStack {
            List {
                switch engine.status {
                case .starting: HStack(spacing: 12) { ProgressView(); Text("Starting TorrServer…") }
                case .failed(let e):
                    VStack(alignment: .leading, spacing: 8) {
                        Text(e); Button("Try again") { Task { await engine.ensureRunning() } }
                    }
                case .ready:
                    if engine.torrents.isEmpty {
                        ContentUnavailableView("No torrents", systemImage: "arrow.down.circle", description: Text("Add a magnet link or a .torrent file with +."))
                            .listRowBackground(Color.clear)
                    }
                }
                ForEach(engine.torrents) { t in
                    NavigationLink(value: t) {
                        HStack(spacing: 14) {
                            Poster(url: t.poster)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(t.display).lineLimit(2)
                                if let s = t.torrent_size, s > 0 {
                                    Text(s.formatted(.byteCount(style: .file))).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .swipeActions { Button("Remove", role: .destructive) { if let h = t.hash { Task { await engine.remove(h) } } } }
                }
            }
            .navigationTitle("Torrents")
            .navigationDestination(for: Torrent.self) { TorrentDetail(torrent: $0) }
            .refreshable { await engine.ensureRunning() }
            .toolbar {
                Menu {
                    Button("Magnet or torrent link", systemImage: "link") { adding = true }
                    Button(".torrent file", systemImage: "doc") { importing = true }
                } label: { Label("Add", systemImage: "plus") }
            }
            .alert("Add torrent", isPresented: $adding) {
                TextField("magnet:?xt=…", text: $link).textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("Add") { let l = link; link = ""; add(l) }
                Button("Cancel", role: .cancel) { link = "" }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [UTType(filenameExtension: "torrent") ?? .data, .data]) { r in
                guard let u = try? r.get() else { return }
                Task { do { try await engine.add(file: u) } catch { message = error.localizedDescription } }
            }
            .onAppear(perform: takeMagnet)
            .onChange(of: router.pendingMagnet) { _, _ in takeMagnet() }
            .notice($message)
        }
    }

    private func takeMagnet() {
        if let m = router.pendingMagnet { router.pendingMagnet = nil; add(m) }
    }
    private func add(_ l: String) {
        Task {
            await engine.ensureRunning()
            do { try await engine.add(link: l.trimmingCharacters(in: .whitespacesAndNewlines)) } catch { message = error.localizedDescription }
        }
    }
}

struct TorrentDetail: View {
    let torrent: Torrent
    @EnvironmentObject var engine: Engine
    @EnvironmentObject var router: Router
    @EnvironmentObject var library: Library
    @State private var live: Torrent?
    @State private var waited = 0

    private var videos: [TorrentFile] {
        (live?.file_stats ?? []).filter { isVideo($0.path ?? "") }
            .sorted { ($0.path ?? "").localizedStandardCompare($1.path ?? "") == .orderedAscending }
    }

    var body: some View {
        List {
            if videos.isEmpty {
                if live?.file_stats?.isEmpty == false { Text("There are no videos in this torrent.") }
                else {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text(waited > 30 ? "Still looking for people sharing this torrent…" : "Getting the file list…")
                    }
                }
            }
            ForEach(videos, id: \.self) { f in
                let name = ((f.path ?? "") as NSString).lastPathComponent
                let id = "torrent:\(torrent.hash ?? ""):\(f.id ?? 1)"
                Button {
                    router.playing = PlayItem(id: id, title: (name as NSString).deletingPathExtension, poster: torrent.poster,
                                              source: .torrent(hash: torrent.hash ?? "", index: f.id ?? 1, name: name))
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(name).lineLimit(2)
                        Text((f.length ?? 0).formatted(.byteCount(style: .file))).font(.caption).foregroundStyle(.secondary)
                        if let r = library.recent.first(where: { $0.id == id }) { ProgressView(value: r.progress) }
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            if let l = live, let p = l.active_peers {
                Section { Text("\(p) peers, \(Int64(l.download_speed ?? 0).formatted(.byteCount(style: .file)))/s").foregroundStyle(.secondary) }
            }
        }
        .navigationTitle(torrent.display)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard let h = torrent.hash else { return }
            while !Task.isCancelled {
                if let t = try? await engine.details(h) { live = t }
                waited += 2
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}

struct Channel: Identifiable { let id = UUID(); let name: String; let logo: String?; let url: String }

func parseM3U(_ text: String, base: URL) -> [Channel] {
    var out: [Channel] = [], name = "", logo: String?
    for raw in text.components(separatedBy: .newlines) {
        let l = raw.trimmingCharacters(in: .whitespaces)
        if l.hasPrefix("#EXTINF") {
            // The title follows the first comma that isn't inside quotes.
            var quoted = false, cut: String.Index?
            for i in l.indices { if l[i] == "\"" { quoted.toggle() } else if l[i] == ",", !quoted { cut = i; break } }
            name = cut.map { String(l[l.index(after: $0)...]).trimmingCharacters(in: .whitespaces) } ?? ""
            logo = l.range(of: "tvg-logo=\"").flatMap { r in l[r.upperBound...].split(separator: "\"", omittingEmptySubsequences: false).first.map(String.init) }
        } else if !l.isEmpty, !l.hasPrefix("#") {
            let u = URL(string: l, relativeTo: base)?.absoluteString ?? l
            out.append(Channel(name: name.isEmpty ? l : name, logo: logo, url: u))
            name = ""; logo = nil
        }
    }
    return out
}

struct PlaylistsView: View {
    @EnvironmentObject var library: Library
    @State private var adding = false
    @State private var name = ""
    @State private var url = ""
    var body: some View {
        NavigationStack {
            List {
                if library.playlists.isEmpty {
                    ContentUnavailableView("No playlists", systemImage: "list.and.film", description: Text("Add the address of an M3U playlist with +."))
                        .listRowBackground(Color.clear)
                }
                ForEach(library.playlists) { p in NavigationLink(p.name, value: p) }
                    .onDelete { library.playlists.remove(atOffsets: $0); library.save() }
            }
            .navigationTitle("Playlists")
            .navigationDestination(for: Playlist.self) { PlaylistDetail(playlist: $0) }
            .toolbar { Button("Add", systemImage: "plus") { adding = true } }
            .alert("Add playlist", isPresented: $adding) {
                TextField("Name", text: $name)
                TextField("https://…/list.m3u", text: $url).textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("Add") {
                    let u = url.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !u.isEmpty { library.playlists.append(Playlist(name: name.isEmpty ? u : name, url: u)); library.save() }
                    name = ""; url = ""
                }
                Button("Cancel", role: .cancel) { name = ""; url = "" }
            }
        }
    }
}

struct PlaylistDetail: View {
    let playlist: Playlist
    @EnvironmentObject var router: Router
    @State private var items: [Channel] = []
    @State private var search = ""
    @State private var error: String?
    @State private var loading = true
    var body: some View {
        List {
            if loading { ProgressView() }
            if let error { Text(error) }
            ForEach(items.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }) { c in
                Button { router.playing = PlayItem(id: "url:" + c.url, title: c.name, poster: c.logo, source: .url(c.url)) } label: {
                    Text(c.name).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
        .searchable(text: $search)
        .navigationTitle(playlist.name)
        .task { await load() }
        .refreshable { await load() }
    }
    private func load() async {
        defer { loading = false }
        guard let u = URL(string: playlist.url) else { error = "This playlist's address isn't valid."; return }
        do {
            let (d, _) = try await URLSession.shared.data(from: u)
            items = parseM3U(String(decoding: d, as: UTF8.self), base: u)
            error = items.isEmpty ? "No videos were found in this playlist." : nil
        } catch { self.error = error.localizedDescription }
    }
}

struct SettingsView: View {
    @EnvironmentObject var engine: Engine
    @AppStorage("smooth") private var smooth = true
    @AppStorage("audioOffset") private var audioOffset = 0.0
    @AppStorage("cacheMs") private var cacheMs = 3000
    @AppStorage("useRemote") private var useRemote = false
    @AppStorage("tmdbKey") private var tmdbKey = ""
    @AppStorage("remoteAddress") private var remote = ""
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Smooth motion", isOn: $smooth)
                    Stepper("Audio delay: \(Int(audioOffset)) ms", value: $audioOffset, in: -500...500, step: 20)
                    Picker("Network buffer", selection: $cacheMs) {
                        Text("1.5 seconds").tag(1500); Text("3 seconds").tag(3000); Text("6 seconds").tag(6000); Text("10 seconds").tag(10000)
                    }
                } header: { Text("Playback") } footer: {
                    Text("Smooth motion adds in-between frames and shows video at up to 1080p. Turn it off for full 4K quality or longer battery life. These apply from the next video you open.")
                }
                Section {
                    Picker("Run TorrServer", selection: $useRemote) { Text("On this iPad").tag(false); Text("On my computer").tag(true) }
                    if useRemote {
                        TextField("192.168.1.10:8090", text: $remote).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                        Button("Connect") { Task { await engine.ensureRunning() } }
                    }
                } header: { Text("Torrents") } footer: {
                    Text("Torrents pause when Kinema is in the background and nothing is playing.")
                }
                .onChange(of: useRemote) { _, _ in engine.torrents = []; Task { await engine.ensureRunning() } }
                Section {
                    TextField("TMDB API key", text: $tmdbKey).textInputAutocapitalization(.never).autocorrectionDisabled()
                } header: { Text("Discover") } footer: {
                    Text("Get a free key at themoviedb.org under Settings, API. It stays on this iPad.")
                }
                Section("About") {
                    Text("Playback by VLC (VLCKit, LGPL 2.1). Torrent streaming by TorrServer (GPL 3.0). This product uses the TMDB API but is not endorsed or certified by TMDB.").font(.footnote).foregroundStyle(.secondary)
                }
            }.navigationTitle("Settings")
        }
    }
}

extension View {
    func notice(_ m: Binding<String?>) -> some View {
        alert(m.wrappedValue ?? "", isPresented: Binding(get: { m.wrappedValue != nil }, set: { if !$0 { m.wrappedValue = nil } })) { Button("OK") {} }
    }
}
