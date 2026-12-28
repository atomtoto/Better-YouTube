import SwiftUI

/// Apple Music-style library: category rows on top, recently watched artwork underneath.
struct LibraryView: View {
    private var player: PlayerManager { .shared }
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var watchLater: WatchLaterStore
    @EnvironmentObject private var auth: GoogleAuthService
    @EnvironmentObject private var webSession: YouTubeWebSession
    @EnvironmentObject private var downloads: DownloadStore
    @ObservedObject private var positions = PlaybackPositionStore.shared
    @StateObject private var viewModel = LibraryViewModel()
    #if os(iOS)
    @AppStorage(SettingsTabPreference.storageKey) private var showsSettingsTab = false
    #endif

    var body: some View {
        List {
            // The account's own channel, first, as Settings puts the Apple Account first. Only
            // with a Google sign-in, and only once loaded: an account may have no channel at all.
            if auth.isSignedIn, viewModel.account != nil || viewModel.isLoading {
                Section {
                    NavigationLink {
                        if let account = viewModel.account {
                            ChannelView(channelId: account.id, initialChannel: account, isOwnChannel: true)
                        }
                    } label: {
                        OwnChannelRow(channel: viewModel.account)
                    }
                    .disabled(viewModel.account == nil)
                }
            }

            Section {
                if auth.isSignedIn || webSession.isSignedIn {
                    if auth.isSignedIn {
                        NavigationLink {
                            SubscriptionsView(
                                channels: viewModel.subscriptions,
                                isLoading: isLoading,
                                message: viewModel.failures[.subscriptions],
                                onRefresh: { await reload() }
                            )
                        } label: {
                            LibraryRow(icon: "person.2.fill", tint: .red, title: "Subscriptions", count: viewModel.subscriptions.count)
                        }

                        NavigationLink {
                            VideoListView(
                                title: "Liked Videos",
                                videos: viewModel.likedVideos,
                                onRefresh: { await reload() },
                                pinnable: .likedVideos,
                                isLoading: isLoading,
                                message: viewModel.failures[.likedVideos]
                            )
                        } label: {
                            LibraryRow(icon: "hand.thumbsup.fill", tint: .blue, title: "Liked Videos", count: viewModel.likedVideos.count)
                        }
                        .contextMenu { PinListButton(list: .likedVideos) }
                    }

                    NavigationLink {
                        PlaylistsView(
                            playlists: viewModel.playlists,
                            isLoading: isLoading,
                            message: viewModel.failures[.playlists],
                            onRefresh: { await reload() }
                        )
                    } label: {
                        LibraryRow(icon: "music.note.list", tint: .orange, title: "Playlists", count: viewModel.playlists.count)
                    }
                } else {
                    signInPrompt
                }

                NavigationLink {
                    VideoListView(
                        title: "Watch Later",
                        videos: watchLater.videos,
                        onDelete: { offsets in
                            Task { await watchLater.remove(atOffsets: offsets) }
                        },
                        onRefresh: { await reload() },
                        pinnable: .watchLater,
                        isLoading: watchLater.isLoading,
                        message: watchLater.errorMessage
                    )
                } label: {
                    LibraryRow(
                        icon: "clock.fill",
                        tint: .indigo,
                        title: "Watch Later",
                        count: watchLater.videos.count
                    )
                }
                .contextMenu { PinListButton(list: .watchLater) }
            } header: {
                Text("YouTube Account")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if let message = viewModel.errorMessage { Text(message) }
                    if let message = watchLater.errorMessage {
                        Text(message)
                    } else if watchLater.usesYouTubeWatchLater {
                        Text("Watch Later is synced with the account connected to youtube.com.")
                    } else {
                        Text("The app's Watch Later can sync between your devices with iCloud Sync in Settings.")
                    }
                }
            }

            Section("Your Library") {
                // First in the section on purpose: it is the only row here that still works with
                // the network off, which is exactly when someone goes looking for it.
                NavigationLink {
                    DownloadsView()
                } label: {
                    LibraryRow(
                        icon: "arrow.down.circle.fill",
                        tint: .green,
                        title: "Downloads",
                        count: downloads.readyRecords.count
                    )
                }
                .contextMenu { PinListButton(list: .downloads) }

                // What was left part-way through, most recently watched first — the list the
                // progress lines under the artwork point at.
                let unfinished = positions.resumable(library.history)
                if !unfinished.isEmpty {
                    NavigationLink {
                        VideoListView(title: "Continue Watching", videos: unfinished)
                    } label: {
                        LibraryRow(icon: "play.circle.fill", tint: .red, title: "Continue Watching", count: unfinished.count)
                    }
                }

                NavigationLink {
                    VideoListView(title: "Favorites", videos: library.favorites, onDelete: library.removeFavorites, pinnable: .favorites)
                } label: {
                    LibraryRow(icon: "heart.fill", tint: .pink, title: "Favorites", count: library.favorites.count)
                }
                .contextMenu { PinListButton(list: .favorites) }

                NavigationLink {
                    VideoListView(title: "History", videos: library.history, onDelete: library.removeFromHistory, pinnable: .history)
                } label: {
                    LibraryRow(icon: "arrow.counterclockwise", tint: .gray, title: "History", count: library.history.count)
                }
                .contextMenu { PinListButton(list: .history) }
            }

            if !library.history.isEmpty {
                Section("Recently Watched") {
                    ForEach(library.history.prefix(6)) { video in
                        Button {
                            player.play(video)
                        } label: {
                            VideoRowView(video: video)
                        }
                        .buttonStyle(.plain)
                        .videoContextMenu(video)
                    }
                }
            }
        }
        .groupedListStyle()
        .warmPage()
        .minimizesPlayerBarOnScroll()
        .navigationTitle("Library")
        .demoMenu()
        .refreshable { await reload() }
        // The chosen playlist may have been renamed on YouTube since.
        .onChange(of: viewModel.playlists) { _, playlists in
            PinnedListStore.shared.update(from: playlists)
        }
        .toolbar {
            #if os(macOS)
            ToolbarItemGroup(placement: .primaryAction) {
                RefreshButton(action: reload)
                SettingsLink {
                    Image(systemName: "gear")
                }
                .accessibilityLabel("Settings")
            }
            #else
            if !showsSettingsTab {
                ToolbarItem(placement: .primaryAction) {
                    NavigationLink {
                        SettingsView()
                    } label: {
                        Image(systemName: "gear")
                    }
                    .accessibilityLabel("Settings")
                }
            }
            #endif
        }
        .task(id: "\(auth.isSignedIn)-\(webSession.hasCheckedSession)-\(webSession.isSignedIn)-\(webSession.feedGeneration)-\(watchLater.sessionRevision)") {
            // Until the cookie jar has been read, youtube.com counts as signed out, and loading
            // then asked for the account's own playlists alone.
            guard webSession.hasCheckedSession else { return }
            if !auth.isSignedIn, !webSession.isSignedIn { viewModel.reset() }
            await reload()
        }
    }

    /// Until the cookie jar has been read nothing has been asked for yet, which isn't an empty
    /// library either.
    private var isLoading: Bool { viewModel.isLoading || !webSession.hasCheckedSession }

    /// What a pull — or, on a Mac, the Refresh button — asks for. Watch Later and the account
    /// side by side: the account's rows shouldn't wait for a Watch Later page to be read.
    private func reload() async {
        let watchLater = watchLater
        async let watchLaterRefresh: Void = watchLater.refresh()
        if auth.isSignedIn || webSession.isSignedIn {
            await viewModel.load(apiSignedIn: auth.isSignedIn, webSignedIn: webSession.isSignedIn)
        }
        await watchLaterRefresh
    }

    private var signInPrompt: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Your YouTube library", systemImage: "person.crop.circle.badge.plus")
                .font(.headline)
            Text("Sign in with Google from Settings to browse your subscriptions, playlists and liked videos. Connect to youtube.com for YouTube's Watch Later. The app's favorites, Watch Later and watch history can sync across your Apple devices with iCloud Sync in Settings.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            OpenSettingsButton()
        }
        .padding(.vertical, 6)
    }
}

private struct LibraryRow: View {
    let icon: String
    let tint: Color
    let title: LocalizedStringKey
    var count: Int?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(tint, in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            Text(title)
                .font(.body)

            Spacer()

            if let count, count > 0 {
                Text("\(count)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

#Preview {
    NavigationStack { LibraryView() }
        .environmentObject(LibraryStore.shared)
        .environmentObject(WatchLaterStore.shared)
        .environmentObject(GoogleAuthService.shared)
        .environmentObject(YouTubeWebSession.shared)
        .environmentObject(NotificationStore.shared)
        .environmentObject(DownloadStore.shared)
        .environmentObject(DownloadManager.shared)
        .environmentObject(DownloadSettings.shared)
        .environmentObject(PlayerManager.shared)
}

/// The signed-in account's channel at the top of Library: its avatar, its name and what it
/// counts, as Settings shows the Apple Account. Shown loading until the channel arrives.
private struct OwnChannelRow: View {
    let channel: Channel?

    var body: some View {
        HStack(spacing: 14) {
            AvatarView(url: channel?.thumbnailURL, size: 60)
            VStack(alignment: .leading, spacing: 3) {
                Text(channel?.title ?? String(localized: "Your Channel"))
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                if channel == nil {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens your channel")
    }

    /// "Your Channel · 1.2K subscribers" — kept to one short line, the count only when the
    /// channel shows it.
    private var detail: String {
        guard let subscribers = channel?.subscriberCount else { return String(localized: "Your Channel") }
        return String(localized: "Your Channel") + " · " + CountFormatter.subscribers(subscribers)
    }
}
