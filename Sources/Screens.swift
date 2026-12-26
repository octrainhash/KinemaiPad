import SwiftUI
import UniformTypeIdentifiers

/// Saves a video for watching offline, and shows how that's going.
struct SaveButton: View {
    let item: PlayItem
    @EnvironmentObject var downloads: Downloads
    @EnvironmentObject var engine: Engine
    var body: some View {
        if case .file = item.source { EmptyView() } else {
            let d = downloads.find(item.id)
            Button {
                switch d?.state {
                case .running: downloads.pause(item.id)
                case .done: break
                default: downloads.start(item, url: engine.playURL(item.source))
                }
            } label: {
                ZStack {
                    switch d?.state {
                    case .running:
                        Circle().stroke(.white.opacity(0.2), lineWidth: 3)
                        Circle().trim(from: 0, to: max(d?.progress ?? 0, 0.03)).stroke(.tint, style: .init(lineWidth: 3, lineCap: .round)).rotationEffect(.degrees(-90))
                        Image(systemName: "pause.fill").font(.caption2)
                    case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint)
                    case .paused: Image(systemName: "arrow.clockwise.circle")
                    case .failed: Image(systemName: "exclamationmark.arrow.circlepath")
                    case nil: Image(systemName: "arrow.down.circle")
                    }
                }.font(.title2).frame(width: 30, height: 30).padding(7).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(d?.state == .running ? "Pause download, \(Int((d?.progress ?? 0) * 100)) percent" : d?.state == .done ? "Downloaded" : "Download for offline")
        }
    }
}

struct DownloadRow: View {
    let d: Download
    var body: some View {
        HStack(spacing: 14) {
            Poster(url: d.item.poster)
            VStack(alignment: .leading, spacing: 6) {
                Text(d.item.title).lineLimit(2)
                if d.state != .done { ProgressView(value: d.progress) }
                Text(line).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            Spacer()
            SaveButton(item: d.item)
        }.contentShape(Rectangle())
    }
    private var line: String {
        let got = d.received.formatted(.byteCount(style: .file)), all = d.total.formatted(.byteCount(style: .file))
        switch d.state {
        case .done: return "Ready offline, \(all)"
        case .running: return d.total > 0 ? "\(got) of \(all)" : "Starting…"
        case .paused: return "Paused at \(got). Tap the arrow to continue."
        case .failed: return d.error ?? "Stopped. Tap the arrow to try again."
        }
    }
}

struct LibraryView: View {
    @EnvironmentObject var library: Library
    @EnvironmentObject var router: Router
    @EnvironmentObject var downloads: Downloads
    @State private var importing = false
    @State private var linking = false
    @State private var link = ""
    @State private var message: String?
    private var unfinished: [PlayItem] { library.recent.filter { $0.progress < 0.95 } }

    var body: some View {
        NavigationStack {
            List {
                if unfinished.isEmpty && library.files.isEmpty && downloads.items.isEmpty {
                    ContentUnavailableView("Nothing here yet", systemImage: "film.stack",
                                           description: Text("Add a video file or link with +, or add a torrent in the Torrents tab."))
                        .listRowBackground(Color.clear)
                }
                if !unfinished.isEmpty {
                    Section("Continue watching") {
                        ForEach(unfinished) { i in
                            Button { router.play(i) } label: { RecentRow(item: i) }.buttonStyle(.plain)
                                .swipeActions { Button("Remove", role: .destructive) { library.forget(i.id) } }
                        }
                    }
                }
                if !downloads.items.isEmpty {
                    Section("Downloads") {
                        ForEach(downloads.items) { d in
                            Button { if d.state == .done { router.play(d.item, queue: downloads.items.filter { $0.state == .done }.map(\.item)) } } label: { DownloadRow(d: d) }
                                .buttonStyle(.plain)
                                .swipeActions { Button("Delete", role: .destructive) { downloads.remove(d.id) } }
                        }
                    }
                }
                if !library.files.isEmpty {
                    Section("Your files") {
                        ForEach(library.files, id: \.self) { f in
                            Button { router.play(PlayItem(id: "file:" + f, title: (f as NSString).deletingPathExtension, source: .file(f))) } label: {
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
                        router.play(PlayItem(id: "url:" + l, title: u.lastPathComponent.isEmpty ? l : u.lastPathComponent, source: .url(l)))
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
                case .starting: HStack(spacing: 12) { ProgressView(); Text(engine.onPC ? "Connecting to your PC…" : "Starting the torrent engine…") }
                case .failed(let e):
                    VStack(alignment: .leading, spacing: 8) {
                        Text(e)
                        HStack(spacing: 20) {
                            Button("Try again") { Task { await engine.ensureRunning() } }
                            if engine.onPC { Button("Use this iPad for now") { engine.ignorePC = true; Task { await engine.ensureRunning() } } }
                        }.buttonStyle(.borderless)
                    }
                case .ready:
                    Label(engine.onPC ? "Running on your PC" : "Running on this iPad", systemImage: engine.onPC ? "desktopcomputer" : "ipad").font(.subheadline).foregroundStyle(.secondary)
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
                let i = torrentItem(torrent, torrent.hash ?? "", f)
                HStack {
                    Button { router.play(i, queue: videos.map { torrentItem(torrent, torrent.hash ?? "", $0) }) } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(((f.path ?? "") as NSString).lastPathComponent).lineLimit(2)
                            Text((f.length ?? 0).formatted(.byteCount(style: .file))).font(.caption).foregroundStyle(.secondary)
                            if let r = library.recent.first(where: { $0.id == i.id }) { ProgressView(value: r.progress) }
                        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    SaveButton(item: i)
                }
            }
            if !videos.isEmpty && !engine.onPC {
                Section { Text("Downloads from this torrent need Kinema to stay open, because it's running on this iPad.").font(.footnote).foregroundStyle(.secondary) }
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

struct SourcesView: View {
    @EnvironmentObject var library: Library
    @EnvironmentObject var index: SourceIndex
    @EnvironmentObject var engine: Engine
    @EnvironmentObject var downloads: Downloads
    @AppStorage("jellyfinServer") private var jellyfin = ""
    @State private var adding = false
    @State private var signingIn = false
    @State private var name = ""
    @State private var url = ""
    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(library.playlists) { p in NavigationLink(p.name, value: p) }
                        .onDelete { library.playlists.remove(atOffsets: $0); library.save() }
                    Button("Add playlist", systemImage: "plus") { adding = true }
                } header: { Text("Playlists") } footer: { Text("Any M3U playlist address.") }
                Section {
                    if Jellyfin.connected && !jellyfin.isEmpty {
                        LabeledContent("Connected", value: jellyfin)
                        Button("Disconnect", role: .destructive) { Jellyfin.signOut(); jellyfin = ""; reload() }
                    } else { Button("Connect Jellyfin", systemImage: "server.rack") { signingIn = true } }
                } header: { Text("Media server") }
                Section {
                    if index.loading { HStack(spacing: 12) { ProgressView(); Text("Reading your sources…") } }
                    LabeledContent("Videos found", value: index.entries.count.formatted())
                    ForEach(index.problems, id: \.self) { Text($0).foregroundStyle(.secondary) }
                    Button("Refresh", systemImage: "arrow.clockwise") { reload() }
                } footer: { Text("Playlists, your media server, torrents, downloads and files are matched to Discover by name. Titles you have show a play symbol there, and open with a list of what you can play.") }
            }
            .navigationTitle("Sources")
            .navigationDestination(for: Playlist.self) { PlaylistDetail(playlist: $0) }
            .sheet(isPresented: $signingIn) { JellyfinSignIn { reload() } }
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
    private func reload() { Task { await index.reload(library); index.rebuild(library, engine, downloads) } }
}

struct JellyfinSignIn: View {
    let done: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var server = ""
    @State private var user = ""
    @State private var password = ""
    @State private var busy = false
    @State private var error: String?
    var body: some View {
        NavigationStack {
            Form {
                TextField("Server address", text: $server).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("User name", text: $user).textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Password", text: $password).textContentType(.password)
                if let error { Text(error).foregroundStyle(.red) }
                Button(busy ? "Connecting…" : "Connect") {
                    busy = true; error = nil
                    Task {
                        do { try await Jellyfin.signIn(server, user, password); done(); dismiss() } catch { self.error = error.localizedDescription }
                        busy = false
                    }
                }.disabled(busy || server.isEmpty || user.isEmpty)
            }
            .navigationTitle("Jellyfin").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Cancel") { dismiss() } }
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
                HStack {
                    let i = PlayItem(id: "url:" + c.url, title: c.name, poster: c.logo, source: .url(c.url))
                    Button { router.play(i) } label: { Text(c.name).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()) }.buttonStyle(.plain)
                    if isVideo(URL(string: c.url)?.path ?? "") { SaveButton(item: i) }
                }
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
    @EnvironmentObject var downloads: Downloads
    @EnvironmentObject var library: Library
    @AppStorage("smooth") private var smooth = true
    @AppStorage("bufferMB") private var bufferMB = 200
    @AppStorage("autoNext") private var autoNext = true
    @AppStorage("backgroundAudio") private var backgroundAudio = false
    @AppStorage("pcAddress") private var pcAddress = ""
    @AppStorage("tmdbKey") private var tmdbKey = ""
    @State private var draft = ""
    @State private var confirming = false
    @State private var wiping = false
    @State private var message: String?
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://my-pc.tailnet.ts.net:8443", text: $draft).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                        .onSubmit(connect)
                    Button(draft.trimmingCharacters(in: .whitespaces).isEmpty ? "Use this iPad" : "Save and connect", action: connect)
                    switch engine.status {
                    case .starting: HStack(spacing: 12) { ProgressView(); Text("Connecting…") }
                    case .ready: Label(engine.onPC ? "Connected to your PC" : "Torrents run on this iPad", systemImage: "checkmark.circle.fill")
                    case .failed(let e): Label(e, systemImage: "exclamationmark.triangle.fill")
                    }
                } header: { Text("PC streaming") } footer: {
                    Text("Paste your PC's Tailscale serve address. Torrents then download on your PC and stream here as you watch. Leave it empty to run torrents on this iPad.")
                }
                Section {
                    Button(role: .destructive) { confirming = true } label: {
                        HStack { Text("Delete all torrents and downloads"); if wiping { Spacer(); ProgressView() } }
                    }.disabled(wiping)
                } header: { Text("Storage") } footer: {
                    Text("Offline downloads use \(downloads.usedBytes.formatted(.byteCount(style: .file))). Videos you added yourself are kept.")
                }
                Section {
                    Toggle("Smooth motion", isOn: $smooth)
                    Toggle("Play next episode automatically", isOn: $autoNext)
                    Toggle("Keep sound playing in the background", isOn: $backgroundAudio)
                    Picker("Rolling buffer", selection: $bufferMB) { ForEach([100, 200, 300, 500], id: \.self) { Text("\($0) MB").tag($0) } }
                } header: { Text("Playback") } footer: {
                    Text("Smooth motion adds in-between frames at your screen's full resolution. HDR films are converted to standard range while it's on. Turn it off for true HDR on screens that support it.")
                }
                Section {
                    TextField("TMDB API key", text: $tmdbKey).textInputAutocapitalization(.never).autocorrectionDisabled()
                } header: { Text("Discover") } footer: { Text("Get a free key at themoviedb.org under Settings, API. It stays on this iPad.") }
                Section("About") {
                    Text("Playback by mpv and FFmpeg (LGPL). Torrent streaming by TorrServer (GPL 3.0). This product uses the TMDB API but is not endorsed or certified by TMDB.").font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
            .onAppear { draft = pcAddress }
            .confirmationDialog("Delete all torrents and downloads?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Delete everything", role: .destructive) {
                    wiping = true
                    Task {
                        downloads.removeAll()
                        let problem = await engine.wipe()
                        library.forgetTorrents()
                        wiping = false
                        message = problem ?? "Everything was deleted."
                    }
                }
            } message: {
                Text(engine.pc == nil ? "This removes every torrent and offline download on this iPad. It can't be undone."
                     : "This removes every torrent on your PC server, and every torrent and offline download on this iPad. It can't be undone.")
            }
            .notice($message)
        }
    }
    private func connect() {
        let t = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty && Engine.parse(t) == nil { message = "That address doesn't look right. It should look like https://my-pc.tailnet.ts.net:8443"; return }
        pcAddress = t; draft = t
        engine.ignorePC = false; engine.torrents = []
        Task { await engine.ensureRunning() }
    }
}

extension View {
    func notice(_ m: Binding<String?>) -> some View {
        alert(m.wrappedValue ?? "", isPresented: Binding(get: { m.wrappedValue != nil }, set: { if !$0 { m.wrappedValue = nil } })) { Button("OK") {} }
    }
}
