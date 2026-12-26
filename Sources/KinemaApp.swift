import SwiftUI
import AVFoundation

@main
struct KinemaApp: App {
    @StateObject private var library = Library()
    @StateObject private var engine = Engine()
    @StateObject private var router = Router()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(library).environmentObject(engine).environmentObject(router)
                .preferredColorScheme(.dark)
                .tint(Color(red: 0.55, green: 0.42, blue: 0.96))
                .task {
                    try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
                    await engine.ensureRunning()
                }
                .onChange(of: phase) { _, p in
                    // iOS closes an app's network ports while it sleeps, so check on every return.
                    if p == .active { Task { await engine.ensureRunning() } } else { library.save() }
                }
                .onOpenURL { url in
                    if url.scheme == "magnet" { router.pendingMagnet = url.absoluteString; router.tab = .torrents }
                }
        }
    }
}

enum Tab: Hashable { case library, discover, torrents, playlists, settings }

@MainActor final class Router: ObservableObject {
    @Published var tab: Tab = .library
    @Published var pendingMagnet: String?
    @Published var playing: PlayItem?
}

struct RootView: View {
    @EnvironmentObject var router: Router
    var body: some View {
        TabView(selection: $router.tab) {
            LibraryView().tabItem { Label("Library", systemImage: "film.stack") }.tag(Tab.library)
            CatalogView().tabItem { Label("Discover", systemImage: "sparkles.tv") }.tag(Tab.discover)
            TorrentsView().tabItem { Label("Torrents", systemImage: "arrow.down.circle") }.tag(Tab.torrents)
            PlaylistsView().tabItem { Label("Playlists", systemImage: "list.and.film") }.tag(Tab.playlists)
            SettingsView().tabItem { Label("Settings", systemImage: "gearshape") }.tag(Tab.settings)
        }
        .fullScreenCover(item: $router.playing) { PlayerView(item: $0) }
    }
}
