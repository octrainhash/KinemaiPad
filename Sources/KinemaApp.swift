import SwiftUI

@main
struct KinemaApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var library = Library()
    @StateObject private var engine = Engine()
    @StateObject private var router = Router()
    @StateObject private var downloads = Downloads()
    @StateObject private var index = SourceIndex()
    @Environment(\.scenePhase) private var phase

    init() {
        // Writing to a connection that has just closed must be an ordinary error, not the end of the app.
        signal(SIGPIPE, SIG_IGN)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(library).environmentObject(engine).environmentObject(router)
                .environmentObject(downloads).environmentObject(index)
                .preferredColorScheme(.dark)
                .tint(Color(red: 0.55, green: 0.42, blue: 0.96))
                .task {
                    #if targetEnvironment(simulator)
                    if ProcessInfo.processInfo.environment["KINEMA_TEST"] != nil { await SimTest(library, engine, router, downloads, index).run(); return }
                    #endif
                    await engine.ensureRunning()
                    await index.reload(library)
                    index.rebuild(library, engine, downloads)
                }
                .onChange(of: phase) { old, p in
                    // iOS closes an app's network ports while it sleeps, so check on every return.
                    if p == .active, old != .active { Task { await engine.ensureRunning() } } else if p == .background { library.save() }
                }
                .onChange(of: engine.torrents) { _, _ in index.rebuild(library, engine, downloads) }
                .onChange(of: library.files) { _, _ in index.rebuild(library, engine, downloads) }
                .onChange(of: downloads.items.filter { $0.state == .done }.count) { _, _ in index.rebuild(library, engine, downloads) }
                .onChange(of: library.playlists) { _, _ in Task { await index.reload(library); index.rebuild(library, engine, downloads) } }
                .onOpenURL { url in
                    if url.scheme == "magnet" { router.pendingMagnet = url.absoluteString; router.tab = .torrents }
                }
        }
    }
}

enum Tab: Hashable { case library, discover, torrents, sources, settings }

@MainActor final class Router: ObservableObject {
    @Published var tab: Tab = .library
    @Published var pendingMagnet: String?
    @Published var playing: PlayItem?
    /// What plays after the current video.
    var queue: [PlayItem] = []
    func play(_ i: PlayItem, queue q: [PlayItem] = []) { queue = q; playing = i }
}

struct RootView: View {
    @EnvironmentObject var router: Router
    var body: some View {
        TabView(selection: $router.tab) {
            LibraryView().tabItem { Label("Library", systemImage: "film.stack") }.tag(Tab.library)
            CatalogView().tabItem { Label("Discover", systemImage: "sparkles.tv") }.tag(Tab.discover)
            TorrentsView().tabItem { Label("Torrents", systemImage: "arrow.down.circle") }.tag(Tab.torrents)
            SourcesView().tabItem { Label("Sources", systemImage: "square.stack.3d.up") }.tag(Tab.sources)
            SettingsView().tabItem { Label("Settings", systemImage: "gearshape") }.tag(Tab.settings)
        }
        .fullScreenCover(item: $router.playing) { PlayerView(item: $0) }
    }
}
