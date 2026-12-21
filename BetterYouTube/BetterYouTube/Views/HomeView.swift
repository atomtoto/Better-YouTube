import SwiftUI

struct HomeView: View {
    private var player: PlayerManager { .shared }
    @EnvironmentObject private var auth: GoogleAuthService
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var notificationStore: NotificationStore
    @EnvironmentObject private var webSession: YouTubeWebSession
    @StateObject private var viewModel = HomeViewModel()
    @StateObject private var youTubeNavigation = YouTubeWebNavigationModel()
    @ObservedObject private var positions = PlaybackPositionStore.shared

    @State private var showsNotifications = false
    @State private var playerIsExpanded = PlayerManager.shared.isExpanded
    @State private var recommendationError: String?
    /// The channel the Google sign-in is for: the one youtube.com should be showing too.
    @State private var googleChannel: Channel?

    /// YouTube's page in place of the app's cards: only on its own segment, and only when
    /// Settings asks for that rendering — or when youtube.com is on the wrong channel, since the
    /// page is where you switch it.
    private var showsYouTubePage: Bool {
        viewModel.feed == .youTube && (webSession.rendering == .youTubePage || wrongChannel != nil)
    }

    /// youtube.com signed in as a channel other than the Google sign-in's, so the home feed is
    /// someone else's recommendations.
    private var wrongChannel: (web: ActiveChannel, google: Channel)? {
        guard viewModel.feed == .youTube, auth.isSignedIn,
              let web = webSession.activeChannel, let google = googleChannel,
              web.differs(from: google) else { return nil }
        return (web, google)
    }

    var body: some View {
        Group {
            if showsYouTubePage {
                // The page scrolls itself, so the picker sits above it rather than inside it.
                VStack(spacing: 12) {
                    feedPickerInContent
                    wrongChannelNotice
                    YouTubeWebFeedView(navigation: youTubeNavigation)
                }
                .padding(.top, 12)
            } else {
                cardFeed
            }
        }
        .background(Color.appBackground)
        .navigationTitle("Home")
        .demoMenu()
        .toolbar {
            #if os(macOS)
            // While a video is playing, the toolbar belongs to the player: the feed selectors
            // have nothing to switch there. This mirrors `isExpanded` into local state because
            // this view does not watch the player otherwise, and should not: the feed would
            // redraw with every playback report.
            if !playerIsExpanded {
                ToolbarItem(placement: .principal) {
                    // `fixedSize` because a segmented picker in a toolbar is given the whole width
                    // otherwise, and hugs its titles with it.
                    feedNavigationBar
                        .fixedSize()
                }

                if viewModel.feed == .youTube || viewModel.feed == .forYou {
                    ToolbarItem(placement: .primaryAction) {
                        Picker("Show as", selection: $webSession.rendering) {
                            ForEach(YouTubeWebSession.FeedRendering.allCases) { rendering in
                                Text(rendering.title).tag(rendering)
                            }
                        }
                        .pickerStyle(.menu)
                        .fixedSize()
                        .disabled(wrongChannel != nil)
                    }
                }
            }

            // Pull-to-refresh below is the phone's affordance; a Mac needs somewhere to click.
            // With the player open, the same button reloads the video instead of the feed.
            ToolbarItem(placement: .primaryAction) {
                RefreshButton { await reloadVisibleContent() }
            }
            #endif

            ToolbarItem(placement: .primaryAction) {
                Button {
                    showsNotifications = true
                } label: {
                    Image(systemName: notificationStore.unreadCount > 0 ? "bell.badge.fill" : "bell")
                        .symbolRenderingMode(notificationStore.unreadCount > 0 ? .multicolor : .monochrome)
                }
                .accessibilityLabel(
                    notificationStore.unreadCount > 0
                        ? "Notifications, \(notificationStore.unreadCount) unread"
                        : "Notifications"
                )
            }
        }
        .sheet(isPresented: $showsNotifications) {
            NotificationsView()
        }
        .alert("YouTube", isPresented: Binding(
            get: { recommendationError != nil },
            set: { if !$0 { recommendationError = nil } }
        )) {
            Button("OK", role: .cancel) { recommendationError = nil }
        } message: {
            Text(recommendationError ?? "")
        }
        // A channel or playlist opened from a link arrives as a bare ID with no title yet; the
        // destination loads the rest rather than showing an empty header.
        .navigationDestination(for: Channel.self) { channel in
            ChannelView(channelId: channel.id, initialChannel: channel.title.isEmpty ? nil : channel)
        }
        .navigationDestination(for: Playlist.self) { PlaylistDetailView(playlist: $0) }
        .refreshable { await refresh(force: true) }
        .onReceive(player.$isExpanded) { playerIsExpanded = $0 }
        .onChange(of: webSession.isSignedIn, initial: true) { _, signedIn in
            viewModel.adoptDefaultFeed(webSignedIn: signedIn)
        }
        .onChange(of: webSession.feedGeneration) { _, _ in
            viewModel.adoptDefaultFeed(webSignedIn: webSession.isSignedIn)
        }
        .task(id: "\(auth.isSignedIn)-\(webSession.activeChannel != nil)") {
            guard auth.isSignedIn else { googleChannel = nil; return }
            // Only once there is a youtube.com channel to compare it with.
            guard webSession.activeChannel != nil, googleChannel == nil else { return }
            googleChannel = try? await YouTubeAPIService.shared.myChannel()
        }
        .task(id: "\(viewModel.feed.rawValue)-\(webSession.rendering.rawValue)-\(webSession.hasCheckedSession)-\(webSession.isSignedIn)-\(webSession.feedGeneration)-\(auth.isSignedIn)-\(wrongChannel != nil)") {
            guard webSession.hasCheckedSession else { return }
            if viewModel.feed == .youTube {
                if !showsYouTubePage { await viewModel.loadYouTubeFeed() }
            } else {
                await viewModel.load(isSignedIn: auth.isSignedIn, library: library)
            }
        }
    }

    /// Pull-to-refresh refreshes what you are looking at.
    private func refresh(force: Bool) async {
        if viewModel.feed == .youTube {
            await viewModel.loadYouTubeFeed(force: force)
        } else {
            await viewModel.load(isSignedIn: auth.isSignedIn, library: library, force: force)
        }
    }

    /// The toolbar's reload answers either screen: the feed while browsing, the video itself
    /// while it plays — from where it stands, not from the start.
    private func reloadVisibleContent() async {
        if playerIsExpanded, let video = player.currentVideo {
            await player.open(
                videoId: video.id,
                fallback: video,
                startTime: player.progress.currentTime
            )
        } else {
            await refresh(force: true)
        }
    }

    // MARK: Pieces

    /// The segmented control. YouTube's own feed is only on offer once there is a session to
    /// read it with — signed out of that, Home is exactly what it was before.
    ///
    /// It carries no margins of its own because the two platforms put it in different places: on
    /// a phone it scrolls with the feed, on a Mac it sits in the window's toolbar. See
    /// `feedPickerInContent` and the toolbar below.
    private var feedPicker: some View {
        Picker("Feed", selection: Binding(get: { viewModel.feed }, set: viewModel.select)) {
            ForEach(HomeViewModel.Feed.allCases) { feed in
                if (feed != .youTube || webSession.isSignedIn)
                    && (feed != .forYou || !webSession.isSignedIn) {
                    Text(feed.title).tag(feed)
                }
            }
        }
        .pickerStyle(.segmented)
    }

    /// Safari-style history control immediately beside the feed tabs. It is present only while
    /// YouTube's live page is the selected feed, on both the in-content iPhone bar and the Mac
    /// toolbar bar.
    private var feedNavigationBar: some View {
        HStack(spacing: 8) {
            if showsYouTubePage {
                Button { youTubeNavigation.goBack() } label: {
                    Image(systemName: "chevron.backward")
                        .font(.body.weight(.semibold))
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!youTubeNavigation.canGoBack)
                .accessibilityLabel("Back")
            }
            feedPicker
        }
    }

    /// Why YouTube's page is showing when Settings asked for cards, and what to do about it.
    @ViewBuilder
    private var wrongChannelNotice: some View {
        if let wrongChannel {
            let expected = wrongChannel.google.handle ?? wrongChannel.google.title
            let current = wrongChannel.web.displayName ?? String(localized: "another channel")
            GroupBox {
                Text("youtube.com is showing the home feed of \(current), not of \(expected), the channel you signed in with Google. Open the menu under your profile picture on the page, choose Switch account, then pick \(expected).")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                Label {
                    Text("Wrong YouTube Channel")
                } icon: {
                    Image(systemName: "person.crop.circle.badge.exclamationmark")
                        .foregroundStyle(.orange)
                }
            }
            .padding(.horizontal, Theme.Spacing.gutter)
        }
    }

    /// The picker where it belongs *in the page*, which is nowhere on a Mac.
    ///
    /// A control that switches what the whole screen is showing belongs in the toolbar on macOS,
    /// not in the scroll view: in the content it scrolls away with the feed, and it reads as a
    /// row of tabs that has somehow ended up below the real title bar. A phone has no toolbar to
    /// put it in, and there the segmented control at the top of the feed is the native answer.
    @ViewBuilder
    private var feedPickerInContent: some View {
        #if os(iOS)
        feedNavigationBar
            .padding(.horizontal, Theme.Spacing.gutter)
        #endif
    }

    private var cardFeed: some View {
        ScrollView {
            LazyVStack(spacing: 24) {
                feedPickerInContent
                continueWatching

                if isLoadingCurrentFeed && viewModel.videos.isEmpty {
                    placeholderFeed
                } else if viewModel.videos.isEmpty {
                    currentEmptyState
                        .padding(.top, 40)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 280, maximum: 440), spacing: 18, alignment: .top)], spacing: 24) {
                        ForEach(viewModel.videos) { video in
                            FeedVideoCard(
                                video: video,
                                avatarURL: viewModel.avatar(for: video.channelId),
                                onPlay: { player.play(video, upNext: viewModel.videos.after(video)) },
                                onNotInterested: notInterestedAction(for: video)
                            )
                            .videoContextMenu(video, onNotInterested: notInterestedAction(for: video))
                        }
                    }
                    .padding(.horizontal, Theme.Spacing.gutter)

                    if let note = feedSourceNote {
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, Theme.Spacing.gutter)
                            .padding(.top, 4)
                    }
                }
            }
            .padding(.vertical, 12)
        }
        .scrollIndicators(.hidden)
        .warmPage()
        .minimizesPlayerBarOnScroll()
    }

    /// What was left part-way through, most recently watched first: the list Library's Continue
    /// Watching opens, from the positions every device shares. Above whichever feed is showing,
    /// and with no network as well — it needs none to be read.
    @ViewBuilder
    private var continueWatching: some View {
        let unfinished = positions.resumable(library.history)
        if !unfinished.isEmpty {
            let shelf = Array(unfinished.prefix(10))
            VStack(alignment: .leading, spacing: 10) {
                NavigationLink {
                    VideoListView(title: "Continue Watching", videos: unfinished)
                } label: {
                    HStack(spacing: 4) {
                        Text("Continue Watching")
                        Image(systemName: "chevron.forward")
                            .foregroundStyle(.secondary)
                            .imageScale(.small)
                    }
                    .font(.title3.weight(.semibold))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, Theme.Spacing.gutter)

                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(shelf) { video in
                            Button {
                                player.play(video, upNext: shelf.after(video))
                            } label: {
                                ContinueWatchingCard(video: video)
                            }
                            .buttonStyle(.plain)
                            .videoContextMenu(video)
                        }
                    }
                    .scrollTargetLayout()
                }
                .contentMargins(.horizontal, Theme.Spacing.gutter, for: .scrollContent)
                .scrollTargetBehavior(.viewAligned)
                .scrollIndicators(.hidden)
            }
        }
    }

    private var isLoadingCurrentFeed: Bool {
        viewModel.feed == .youTube ? viewModel.isLoadingYouTube : viewModel.isLoading
    }

    private func notInterestedAction(for video: Video) -> (() -> Void)? {
        guard viewModel.feed == .youTube else { return nil }
        return {
            Task {
                do {
                    try await viewModel.markNotInterested(video)
                } catch is CancellationError {
                    // A changed account invalidates the action without changing the new feed.
                } catch {
                    recommendationError = error.localizedDescription
                }
            }
        }
    }

    @ViewBuilder
    private var currentEmptyState: some View {
        if viewModel.feed == .youTube {
            ContentUnavailableView {
                Label("Nothing Read Yet", systemImage: "sparkles.tv")
            } description: {
                if let issue = viewModel.youTubeIssue {
                    Text(issue)
                } else {
                    Text("Pull down to read YouTube's home page again.")
                }
            }
        } else {
            emptyState
        }
    }

    /// Where the feed comes from, at the foot of it. Neither of these two is what it might be
    /// taken for, and a feed that quietly pretends otherwise is worse than one that says so.
    private var feedSourceNote: String? {
        switch viewModel.feed {
        case .youTube:
            return String(localized: "The order comes from your YouTube home page, read in a signed-in web view. Everything shown about each video comes from the Data API.")
        case .forYou:
            return String(localized: "YouTube's personalized feed isn't open to apps. For You mixes YouTube's own charts for the categories you watch with new uploads from the channels you watch most.")
        case .subscriptions:
            return nil
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if let message = viewModel.errorMessage {
            ContentUnavailableView {
                Label("Couldn't Load Videos", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again") {
                    Task { await refresh(force: true) }
                }
            }
        } else {
            ContentUnavailableView(
                auth.isSignedIn ? "Nothing New Yet" : "Your Feed Lives Here",
                systemImage: "sparkles.tv",
                description: Text(auth.isSignedIn
                    ? "Watch a few videos and this feed will fill up with more from the channels you spend time on."
                    : "Sign in with Google in Settings to see your subscriptions, or search for something to get started.")
            )
        }
    }

    private var placeholderFeed: some View {
        VStack(spacing: 24) {
            ForEach(0..<3, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 10) {
                    RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                        .fill(Color.appTertiaryFill)
                        .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    HStack(spacing: 10) {
                        Circle()
                            .fill(Color.appTertiaryFill)
                            .frame(width: 36, height: 36)
                        VStack(alignment: .leading, spacing: 6) {
                            Capsule().fill(Color.appTertiaryFill).frame(height: 12)
                            Capsule().fill(Color.appTertiaryFill).frame(width: 140, height: 10)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, Theme.Spacing.gutter)
        .redacted(reason: .placeholder)
    }
}

/// One video on the Continue Watching shelf: its picture with how far it got, and its title.
private struct ContinueWatchingCard: View {
    let video: Video

    @EnvironmentObject private var downloads: DownloadStore
    @ObservedObject private var positions = PlaybackPositionStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ArtworkView(
                url: downloads.artworkURL(for: video),
                duration: video.duration,
                progress: positions.watchedFraction(for: video.id)
            )
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .downloadedBadge(video, downloads: downloads)

            Text(video.title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(2, reservesSpace: true)
                .multilineTextAlignment(.leading)
            Text(video.channelTitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        // Two and a part of the next on a phone, so the shelf shows it scrolls; more on a wider
        // screen.
        .containerRelativeFrame(.horizontal) { length, _ in
            let columns = max(2, (length / 260).rounded(.down))
            return (length - 12 * columns) / (columns + 0.3)
        }
        .contentShape(Rectangle())
    }
}

/// Long-press actions shared by every video presentation.
struct VideoContextMenu: ViewModifier {
    let video: Video
    var onNotInterested: (() -> Void)? = nil
    @State private var showsPlaylistPicker = false
    @State private var saveError: String?
    func body(content: Content) -> some View {
        content
        #if os(iOS)
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        #endif
        .contextMenu {
            VideoMenuItems(
                video: video,
                showPlaylistPicker: { showsPlaylistPicker = true },
                reportWatchLaterError: { saveError = $0 },
                onNotInterested: onNotInterested
            )
        }
        .sheet(isPresented: $showsPlaylistPicker) { PlaylistPickerView(video: video) }
        .alert("Watch Later", isPresented: Binding(
            get: { saveError != nil }, set: { if !$0 { saveError = nil } }
        )) {
            Button("OK", role: .cancel) { saveError = nil }
        } message: { Text(saveError ?? "") }
    }
}

/// The single source of truth for both a video's long-press menu and its ellipsis menu.
struct VideoMenuItems: View {
    let video: Video
    let showPlaylistPicker: () -> Void
    let reportWatchLaterError: (String?) -> Void
    var onNotInterested: (() -> Void)? = nil

    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var watchLater: WatchLaterStore
    @EnvironmentObject private var downloads: DownloadStore
    @EnvironmentObject private var downloadManager: DownloadManager
    @EnvironmentObject private var player: PlayerManager

    @ViewBuilder
    var body: some View {
        Button {
            player.playAfterCurrent(video)
        } label: {
            Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward")
        }
        .disabled(player.playsNext(video))

        Button {
            Task {
                await watchLater.toggle(video)
                reportWatchLaterError(watchLater.errorMessage)
            }
        } label: {
            Label(
                watchLater.contains(video) ? "Remove from Watch Later" : "Add to Watch Later",
                systemImage: watchLater.contains(video) ? "clock.badge.xmark" : "clock"
            )
        }
        .disabled(watchLater.pendingVideoIDs.contains(video.id))

        Button(action: showPlaylistPicker) {
            Label("Add to Playlist…", systemImage: "text.badge.plus")
        }

        Button {
            library.toggleFavorite(video)
        } label: {
            Label(
                library.isFavorite(video) ? "Remove from Favorites" : "Add to Favorites",
                systemImage: library.isFavorite(video) ? "heart.slash" : "heart"
            )
        }

        DownloadMenuButton(video: video, store: downloads, manager: downloadManager)

        if downloads.isDownloaded(video.id) {
            DownloadAudioMenuItems(videoId: video.id, extraction: .shared)
        }

        if let url = video.watchURL {
            ShareLink(item: url) {
                Label("Share", systemImage: "square.and.arrow.up")
            }
        }

        if let onNotInterested {
            Button(action: onNotInterested) {
                Label("Not Interested", systemImage: "hand.thumbsdown")
            }
        }
    }
}

extension View {
    func videoContextMenu(_ video: Video, onNotInterested: (() -> Void)? = nil) -> some View {
        modifier(VideoContextMenu(video: video, onNotInterested: onNotInterested))
    }
}

#Preview {
    NavigationStack { HomeView() }
        .environmentObject(APIKeyStore.shared)
        .environmentObject(LibraryStore.shared)
        .environmentObject(WatchLaterStore.shared)
        .environmentObject(GoogleAuthService.shared)
        .environmentObject(NotificationStore.shared)
        .environmentObject(AppRouter.shared)
        .environmentObject(YouTubeWebSession.shared)
}
