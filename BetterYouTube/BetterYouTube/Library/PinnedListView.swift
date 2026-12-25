import SwiftUI

/// What the tab — on a Mac, the sidebar row — of the chosen list shows.
struct PinnedListScreen: View {
    @ObservedObject private var pins = PinnedListStore.shared
    @EnvironmentObject private var auth: GoogleAuthService
    @EnvironmentObject private var webSession: YouTubeWebSession

    var body: some View {
        Group {
            switch pins.list {
            case .watchLater:
                PinnedWatchLaterView()
            case .likedVideos:
                PinnedLikedVideosView()
            case .favorites:
                PinnedFavoritesView()
            case .history:
                PinnedHistoryView()
            case .downloads:
                DownloadsView(isTabRoot: true)
            case .playlist(let playlist, _):
                PlaylistDetailView(playlist: playlist, refreshesDetails: true)
                    // Again for one that couldn't be read when it was chosen.
                    .task { await pins.learnSymbol() }
            case nil:
                // The tab is on its way out.
                Color.clear
            }
        }
        // Another list, or another account, is another screen: nothing of the last one is kept.
        .id("\(pins.list?.id ?? "")|\(auth.isSignedIn)|\(webSession.isSignedIn)|\(webSession.feedGeneration)")
        .demoMenu()
    }
}

private struct PinnedWatchLaterView: View {
    @EnvironmentObject private var watchLater: WatchLaterStore

    var body: some View {
        VideoListView(
            title: "Watch Later",
            videos: watchLater.videos,
            onDelete: { offsets in
                Task { await watchLater.remove(atOffsets: offsets) }
            },
            onRefresh: { await watchLater.refresh() },
            pinnable: .watchLater,
            isTabRoot: true,
            isLoading: watchLater.isLoading,
            message: watchLater.errorMessage
        )
        // Also once youtube.com's session is confirmed, or replaced.
        .task(id: watchLater.sessionRevision) { await watchLater.refresh() }
    }
}

private struct PinnedFavoritesView: View {
    @EnvironmentObject private var library: LibraryStore

    var body: some View {
        VideoListView(
            title: "Favorites",
            videos: library.favorites,
            onDelete: library.removeFavorites,
            pinnable: .favorites,
            isTabRoot: true
        )
    }
}

private struct PinnedHistoryView: View {
    @EnvironmentObject private var library: LibraryStore

    var body: some View {
        VideoListView(
            title: "History",
            videos: library.history,
            onDelete: library.removeFromHistory,
            pinnable: .history,
            isTabRoot: true
        )
    }
}

/// Liked videos, read from the Google account. They open on the copy Library keeps.
private struct PinnedLikedVideosView: View {
    @EnvironmentObject private var auth: GoogleAuthService
    @StateObject private var viewModel = LikedVideosViewModel()

    var body: some View {
        if auth.isSignedIn {
            VideoListView(
                title: "Liked Videos",
                videos: viewModel.videos,
                onRefresh: { await viewModel.load() },
                pinnable: .likedVideos,
                isTabRoot: true,
                isLoading: viewModel.isLoading,
                message: viewModel.errorMessage
            )
            .task { await viewModel.load() }
        } else {
            ContentUnavailableView {
                Label("Liked Videos", systemImage: "hand.thumbsup")
            } description: {
                Text("Sign in with Google from Settings to see the videos you liked.")
            } actions: {
                OpenSettingsButton()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .warmPage()
            .navigationTitle("Liked Videos")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    PinListButton(list: .likedVideos)
                }
            }
        }
    }
}

@MainActor
private final class LikedVideosViewModel: ObservableObject {
    @Published private(set) var videos: [Video] = []
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?

    /// None during a demo, as for Library.
    private let cache: AccountLibraryCache? = DemoMode.isRunning ? nil : .shared

    init() {
        videos = cache?.load(.likedVideos) ?? []
    }

    func load() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        errorMessage = nil
        do {
            let fetched = try await YouTubeAPIService.shared.likedVideos()
            // The account may have been signed out meanwhile, which took this screen with it.
            guard !Task.isCancelled, GoogleAuthService.shared.isSignedIn else { return }
            videos = fetched
            cache?.save(fetched, as: .likedVideos)
        } catch {
            // Leaving the tab cancels the request, which is nothing to report.
            if !Task.isCancelled { errorMessage = error.localizedDescription }
        }
    }
}

/// Puts a list beside the app's sections, or takes it away again: a menu item on a long press,
/// and a button in the list's own toolbar.
struct PinListButton: View {
    let list: PinnedList
    @ObservedObject private var pins = PinnedListStore.shared

    var body: some View {
        let isPinned = pins.isPinned(list)
        Button {
            pins.toggle(list)
        } label: {
            #if os(macOS)
            Label(isPinned ? "Remove from Sidebar" : "Show in Sidebar",
                  systemImage: isPinned ? "pin.slash" : "pin")
            #else
            Label(isPinned ? "Remove from Tab Bar" : "Show in Tab Bar",
                  systemImage: isPinned ? "pin.slash" : "pin")
            #endif
        }
    }
}

/// The same choice from Settings: any of the app's lists or of the account's playlists, or none.
struct PinnedListPicker: View {
    @ObservedObject private var pins = PinnedListStore.shared
    @EnvironmentObject private var auth: GoogleAuthService
    @EnvironmentObject private var webSession: YouTubeWebSession
    /// For the playlists, which it has from last time.
    @StateObject private var library = LibraryViewModel()

    /// Liked Videos only with a Google sign-in to read them with.
    private var appLists: [PinnedList] {
        PinnedList.appLists.filter { $0 != .likedVideos || auth.isSignedIn || pins.isPinned($0) }
    }

    /// The account's playlists, and the chosen one if it isn't among them: a channel's, say.
    private var playlists: [PinnedList] {
        let owned = library.playlists.map { PinnedList.playlist($0) }
        guard let chosen = pins.list, case .playlist = chosen,
              !owned.contains(where: { $0.id == chosen.id }) else { return owned }
        return [chosen] + owned
    }

    private var selection: Binding<String?> {
        Binding(
            get: { pins.list?.id },
            set: { id in pins.pin((appLists + playlists).first { $0.id == id }) }
        )
    }

    var body: some View {
        picker
            .task(id: "\(auth.isSignedIn)-\(webSession.hasCheckedSession)-\(webSession.isSignedIn)") {
                // Only when there is nothing to offer: Library keeps the list up to date.
                guard webSession.hasCheckedSession, library.playlists.isEmpty,
                      auth.isSignedIn || webSession.isSignedIn else { return }
                await library.load(apiSignedIn: auth.isSignedIn, webSignedIn: webSession.isSignedIn)
            }
    }

    @ViewBuilder
    private var picker: some View {
        #if os(macOS)
        Picker("Playlist in Sidebar", selection: selection) { options }
        #else
        // A screen of its own: an account can have far more playlists than a menu holds.
        Picker("Playlist in Tab Bar", selection: selection) { options }
            .pickerStyle(.navigationLink)
        #endif
    }

    @ViewBuilder
    private var options: some View {
        Text("None").tag(String?.none)
        Section("Lists") {
            ForEach(appLists, id: \.id) { list in
                option(list)
            }
        }
        if !playlists.isEmpty {
            Section("Playlists") {
                ForEach(playlists, id: \.id) { list in
                    option(list)
                }
            }
        }
    }

    private func option(_ list: PinnedList) -> some View {
        Label(list.title, systemImage: list.symbol)
            .tag(Optional(list.id))
    }
}
