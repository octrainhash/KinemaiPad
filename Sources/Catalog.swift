import SwiftUI
import Combine

struct Title: Codable, Identifiable, Hashable {
    var id: Int
    var title: String?
    var name: String?
    var original_title: String?
    var original_name: String?
    var overview: String?
    var poster_path: String?
    var backdrop_path: String?
    var release_date: String?
    var first_air_date: String?
    var vote_average: Double?
    var media_type: String?
    var isShow: Bool { media_type.map { $0 == "tv" } ?? (name != nil && title == nil) }
    var display: String { title ?? name ?? "Untitled" }
    var year: String { String((release_date ?? first_air_date ?? "").prefix(4)) }
}

struct TitleDetails: Codable {
    struct Genre: Codable { var name: String }
    struct Video: Codable { var key: String; var site: String; var type: String }
    struct Videos: Codable { var results: [Video] }
    struct Person: Codable { var name: String; var character: String? }
    struct Credits: Codable { var cast: [Person] }
    struct Provider: Codable { var provider_name: String }
    struct Region: Codable { var link: String?; var flatrate: [Provider]?; var free: [Provider]?; var ads: [Provider]?; var rent: [Provider]?; var buy: [Provider]? }
    struct Providers: Codable { var results: [String: Region] }
    var runtime: Int?
    var number_of_seasons: Int?
    var genres: [Genre]?
    var videos: Videos?
    var credits: Credits?
    var watch: Providers?
    enum CodingKeys: String, CodingKey { case runtime, number_of_seasons, genres, videos, credits, watch = "watch/providers" }
}

/// Movie and show information from The Movie Database, using the person's own free key.
enum TMDB {
    static var key: String { (UserDefaults.standard.string(forKey: "tmdbKey") ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
    private struct Page: Codable { var results: [Title] }

    static func fetch<T: Decodable>(_ path: String, _ query: [String: String] = [:]) async throws -> T {
        var c = URLComponents(string: "https://api.themoviedb.org/3/" + path)!
        var q = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        q.append(URLQueryItem(name: "language", value: Locale.current.identifier(.bcp47)))
        let k = key
        if k.count <= 40 { q.append(URLQueryItem(name: "api_key", value: k)) }
        c.queryItems = q
        var r = URLRequest(url: c.url!)
        if k.count > 40 { r.setValue("Bearer " + k, forHTTPHeaderField: "Authorization") }
        let (d, resp) = try await URLSession.shared.data(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 { throw EngineError(text: "TMDB didn't accept that key. Check it in Settings.") }
        guard code == 200 else { throw EngineError(text: "TMDB error \(code)") }
        return try JSONDecoder().decode(T.self, from: d)
    }

    static func list(_ path: String, _ query: [String: String] = [:]) async throws -> [Title] {
        let p: Page = try await fetch(path, query)
        return p.results.filter { $0.media_type != "person" }
    }
    static func details(_ t: Title) async throws -> TitleDetails {
        try await fetch((t.isShow ? "tv/" : "movie/") + String(t.id), ["append_to_response": "videos,credits,watch/providers"])
    }
    static func image(_ path: String?, _ size: String) -> URL? { path.flatMap { URL(string: "https://image.tmdb.org/t/p/\(size)\($0)") } }
}

struct CatalogView: View {
    @AppStorage("tmdbKey") private var key = ""
    @EnvironmentObject var router: Router
    @EnvironmentObject var index: SourceIndex
    @State private var mine: [Title] = []
    @State private var rows: [(String, [Title])] = []
    @State private var found: [Title] = []
    @State private var search = ""
    @State private var error: String?
    private let feeds = [("Trending", "trending/all/week"), ("In cinemas", "movie/now_playing"), ("Popular movies", "movie/popular"),
                         ("Popular shows", "tv/popular"), ("Top rated movies", "movie/top_rated"), ("Top rated shows", "tv/top_rated")]

    var body: some View {
        NavigationStack {
            ScrollView {
                if key.isEmpty {
                    ContentUnavailableView {
                        Label("Add your TMDB key", systemImage: "key")
                    } description: {
                        Text("Movies and shows come from The Movie Database. Get a free API key at themoviedb.org, then paste it in Settings.")
                    } actions: { Button("Open Settings") { router.tab = .settings }.buttonStyle(.borderedProminent) }
                    .padding(.top, 80)
                } else if !search.isEmpty {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 16)], spacing: 20) { ForEach(found) { card($0) } }.padding()
                } else {
                    if let error { Text(error).padding() }
                    LazyVStack(alignment: .leading, spacing: 28) {
                        ForEach((mine.isEmpty ? [] : [("In your sources", mine)]) + rows, id: \.0) { row in
                            VStack(alignment: .leading, spacing: 10) {
                                Text(row.0).font(.title2.bold()).padding(.horizontal)
                                ScrollView(.horizontal, showsIndicators: false) {
                                    LazyHStack(alignment: .top, spacing: 14) { ForEach(row.1) { card($0) } }.padding(.horizontal)
                                }
                            }
                        }
                    }.padding(.vertical)
                }
            }
            .navigationTitle("Discover")
            .navigationDestination(for: Title.self) { TitleView(title: $0) }
            .searchable(text: $search, prompt: "Movies and shows")
            .task(id: search) {
                let q = search.trimmingCharacters(in: .whitespaces)
                guard !q.isEmpty, !key.isEmpty else { found = []; return }
                try? await Task.sleep(for: .milliseconds(350))
                if Task.isCancelled { return }
                if let r = try? await TMDB.list("search/multi", ["query": q]) { found = r }
            }
            .task(id: key) { await load() }
            .task(id: "\(key.isEmpty)\(index.entries.count)") { await loadMine() }
            .refreshable { await load() }
        }
    }

    private func load() async {
        guard !key.isEmpty else { return }
        error = nil
        var out: [(String, [Title])] = []
        for f in feeds {
            do { out.append((f.0, try await TMDB.list(f.1))); rows = out }
            catch { if !Task.isCancelled { self.error = error.localizedDescription }; return }
        }
    }

    /// Looks up posters and ratings for what the person already has.
    private func loadMine() async {
        guard !key.isEmpty else { return }
        var out: [Title] = [], seen = Set<Int>()
        for n in index.titles.prefix(60) {
            if Task.isCancelled { return }
            var q = ["query": n.title]
            if let y = n.year { q[n.season == nil ? "year" : "first_air_date_year"] = String(y) }
            guard let r = try? await TMDB.list(n.season == nil ? "search/movie" : "search/tv", q),
                  var t = r.first(where: { [$0.title, $0.name, $0.original_title, $0.original_name].compactMap { $0 }.contains { normalized($0) == n.key } }) else { continue }
            t.media_type = n.season == nil ? "movie" : "tv"
            if seen.insert(t.id).inserted { out.append(t); if out.count % 6 == 0 { mine = out } }
        }
        mine = out
    }

    private func card(_ t: Title) -> some View {
        NavigationLink(value: t) {
            VStack(alignment: .leading, spacing: 6) {
                AsyncImage(url: TMDB.image(t.poster_path, "w342")) { $0.resizable().scaledToFill() } placeholder: { Color.white.opacity(0.08) }
                    .frame(width: 130, height: 195).clipShape(RoundedRectangle(cornerRadius: 10))
                Text(t.display).font(.subheadline).lineLimit(2, reservesSpace: true)
                HStack(spacing: 6) {
                    Text(t.year)
                    if let v = t.vote_average, v > 0 { Text("★ " + String(format: "%.1f", v)) }
                    if !index.matches(t).isEmpty { Image(systemName: "play.circle.fill").foregroundStyle(.tint).accessibilityLabel("In your sources") }
                }.font(.caption).foregroundStyle(.secondary)
            }.frame(width: 130, alignment: .leading)
        }.buttonStyle(.plain)
    }
}

struct TitleView: View {
    let title: Title
    @State private var info: TitleDetails?
    @State private var season = 1
    @EnvironmentObject var index: SourceIndex
    @EnvironmentObject var router: Router
    @EnvironmentObject var engine: Engine
    @EnvironmentObject var downloads: Downloads
    @EnvironmentObject var library: Library
    @Environment(\.openURL) private var openURL

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Color.clear.frame(height: 300).overlay {
                    AsyncImage(url: TMDB.image(title.backdrop_path, "w1280")) { $0.resizable().scaledToFill() } placeholder: { Color.white.opacity(0.06) }
                }.clipped()
                VStack(alignment: .leading, spacing: 14) {
                    Text(title.display).font(.largeTitle.bold())
                    Text(facts).foregroundStyle(.secondary)
                    if let v = info?.videos?.results.first(where: { $0.site == "YouTube" && $0.type == "Trailer" }),
                       let u = URL(string: "https://www.youtube.com/watch?v=" + v.key) {
                        Button("Watch trailer", systemImage: "play.fill") { openURL(u) }.buttonStyle(.borderedProminent)
                    }
                    mySources
                    if let o = title.overview, !o.isEmpty { Text(o) }
                    if let c = info?.credits?.cast.prefix(8), !c.isEmpty {
                        Text("Cast").font(.headline)
                        Text(c.map(\.name).joined(separator: ", ")).foregroundStyle(.secondary)
                    }
                    if let r = info?.watch?.results[Locale.current.region?.identifier ?? "US"] {
                        Text("Where to watch").font(.headline)
                        offers("Stream", r.flatrate); offers("Free", (r.free ?? []) + (r.ads ?? []))
                        offers("Rent", r.rent); offers("Buy", r.buy)
                        if let l = r.link.flatMap({ URL(string: $0) }) { Button("See all options") { openURL(l) } }
                        Text("Availability from JustWatch").font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(.horizontal, 24)
            }.padding(.bottom, 40)
        }
        .navigationBarTitleDisplayMode(.inline)
        .task { info = try? await TMDB.details(title) }
    }

    /// Plays from whatever the person has added: playlists, media server, files, downloads or torrents.
    @ViewBuilder private var mySources: some View {
        let all = index.matches(title)
        if !all.isEmpty {
            let seasons = Array(Set(all.compactMap(\.name.season))).sorted()
            let shown = title.isShow ? all.filter { $0.name.season == (seasons.contains(season) ? season : seasons.first) } : all
            HStack {
                Text("In your sources").font(.headline)
                if seasons.count > 1 { Picker("Season", selection: $season) { ForEach(seasons, id: \.self) { Text("Season \($0)").tag($0) } } }
            }
            ForEach(shown.prefix(200)) { e in
                HStack(spacing: 14) {
                    Button { router.play(playable(e), queue: shown.map(playable)) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "play.fill")
                            VStack(alignment: .leading) {
                                Text(title.isShow ? "Episode \(e.name.episode ?? 0)" : e.item.title).lineLimit(1)
                                Text(e.origin).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    SaveButton(item: playable(e))
                }
                .padding(12).background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }
    private func playable(_ e: SourceEntry) -> PlayItem {
        var i = e.item
        if i.poster == nil { i.poster = TMDB.image(title.poster_path, "w342")?.absoluteString }
        i.title = title.isShow ? "\(title.display) S\(e.name.season ?? 0)E\(e.name.episode ?? 0)" : title.display + (title.year.isEmpty ? "" : " (\(title.year))")
        return i
    }

    private var facts: String {
        var f = [title.year]
        if let r = info?.runtime, r > 0 { f.append("\(r) min") }
        if let s = info?.number_of_seasons { f.append(s == 1 ? "1 season" : "\(s) seasons") }
        if let v = title.vote_average, v > 0 { f.append("★ " + String(format: "%.1f", v)) }
        if let g = info?.genres?.map(\.name).joined(separator: ", ") { f.append(g) }
        return f.filter { !$0.isEmpty }.joined(separator: "  ")
    }
    @ViewBuilder private func offers(_ label: String, _ p: [TitleDetails.Provider]?) -> some View {
        if let p, !p.isEmpty { Text("\(label): \(p.map(\.provider_name).joined(separator: ", "))") }
    }
}
