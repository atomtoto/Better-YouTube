import SwiftUI

/// How the account's playlists are listed — the order the account keeps them in until asked
/// otherwise.
enum PlaylistsSortOrder: String, CaseIterable, Identifiable {
    case account
    case title
    case videos

    static let storageKey = Preferences.Key.playlistsSortOrder.rawValue

    var id: String { rawValue }

    /// What the menu calls each order. `title` is one of the orders already.
    var label: LocalizedStringKey {
        switch self {
        case .account: "Account Order"
        case .title: "Title"
        case .videos: "Most Videos"
        }
    }

    /// The playlists in that order. Ties — two with the same name, two with as many videos — keep
    /// the order they arrived in, so the list only moves when the order says it should.
    func sorted(_ playlists: [Playlist]) -> [Playlist] {
        guard self != .account, playlists.count > 1 else { return playlists }
        let arrival = arrivalOrder(of: playlists.map(\.id))
        return playlists.sorted { left, right in
            switch self {
            case .account:
                break
            case .title:
                let order = left.title.localizedStandardCompare(right.title)
                if order != .orderedSame { return order == .orderedAscending }
            case .videos:
                switch (left.itemCount, right.itemCount) {
                case let (leftCount?, rightCount?) where leftCount != rightCount:
                    return leftCount > rightCount
                case (.some, nil):
                    return true
                case (nil, .some):
                    return false
                default:
                    break
                }
            }
            return (arrival[left.id] ?? 0) < (arrival[right.id] ?? 0)
        }
    }
}

/// How a playlist's videos are listed — the order the playlist itself keeps until asked
/// otherwise.
enum PlaylistVideosSortOrder: String, CaseIterable, Identifiable {
    case playlist
    case reversed
    case newest
    case oldest
    case mostViewed
    case title

    static let storageKey = Preferences.Key.playlistVideosSortOrder.rawValue

    var id: String { rawValue }

    /// What the menu calls each order. `title` is one of the orders already.
    var label: LocalizedStringKey {
        switch self {
        case .playlist: "Playlist Order"
        case .reversed: "Playlist Order Reversed"
        case .newest: "Newest First"
        case .oldest: "Oldest First"
        case .mostViewed: "Most Viewed"
        case .title: "Title"
        }
    }

    /// Whether the order is made of what YouTube's own page doesn't say. A playlist read from the
    /// website carries a title and a thumbnail and nothing else — no date, no view count — and
    /// those two have to be asked of the Data API before these orders can mean anything.
    var needsDetails: Bool {
        switch self {
        case .newest, .oldest, .mostViewed: true
        case .playlist, .reversed, .title: false
        }
    }

    /// The videos in that order, which is what the list shows and what Play, Shuffle and the
    /// queue behind them follow. A video with no date, or no view count to speak of, has nothing
    /// to be sorted by: it goes last either way. Ties keep the playlist's own order, so the same
    /// list always reads the same.
    func sorted(_ videos: [Video]) -> [Video] {
        guard self != .playlist, videos.count > 1 else { return videos }
        // The playlist's own order turned around: nothing to compare, only to read backwards.
        guard self != .reversed else { return Array(videos.reversed()) }
        let arrival = arrivalOrder(of: videos.map(\.id))
        return videos.sorted { left, right in
            switch self {
            case .playlist, .reversed:
                break
            case .newest, .oldest:
                switch (left.publishedAt, right.publishedAt) {
                case let (leftDate?, rightDate?) where leftDate != rightDate:
                    return self == .newest ? leftDate > rightDate : leftDate < rightDate
                case (.some, nil):
                    return true
                case (nil, .some):
                    return false
                default:
                    break
                }
            case .mostViewed:
                switch (left.viewCount, right.viewCount) {
                case let (leftViews?, rightViews?) where leftViews != rightViews:
                    return leftViews > rightViews
                case (.some, nil):
                    return true
                case (nil, .some):
                    return false
                default:
                    break
                }
            case .title:
                let order = left.title.localizedStandardCompare(right.title)
                if order != .orderedSame { return order == .orderedAscending }
            }
            return (arrival[left.id] ?? 0) < (arrival[right.id] ?? 0)
        }
    }
}

/// Where each id first turned up in a list, so a sort leaves everything it doesn't sort by where
/// it was.
private func arrivalOrder(of ids: [String]) -> [String: Int] {
    var arrival: [String: Int] = [:]
    for (index, id) in ids.enumerated() where arrival[id] == nil { arrival[id] = index }
    return arrival
}

/// The ways a list can be ordered, as a menu: the order in use is the one checked, which is what
/// a `Picker` inside a `Menu` draws — the shape the system uses for exactly this.
private struct SortMenu<Order: Identifiable & Hashable & CaseIterable>: View {
    @Binding var selection: Order
    /// What the menu calls each order. A closure rather than a protocol requirement, so the
    /// wording stays with the list it sorts.
    let title: (Order) -> LocalizedStringKey

    var body: some View {
        Menu {
            Picker("Sort By", selection: $selection) {
                ForEach(Array(Order.allCases)) { order in
                    Text(title(order)).tag(order)
                }
            }
        } label: {
            Label("Sort By", systemImage: "arrow.up.arrow.down")
        }
    }
}

/// A list with nothing in it: still loading, not read, or truly empty — three things that used to
/// look like the last one. It scrolls all the same, so that it pulls to refresh like the list that
/// would be there.
private struct EmptyListPage<Placeholder: View>: View {
    let isLoading: Bool
    /// What says the list couldn't be read, and why it couldn't.
    let failureTitle: LocalizedStringKey
    let message: String?
    let onRefresh: (@Sendable () async -> Void)?
    /// What to say of a list with nothing in it.
    @ViewBuilder let placeholder: Placeholder

    var body: some View {
        ScrollView {
            Group {
                if isLoading {
                    ProgressView()
                } else if let message {
                    ContentUnavailableView {
                        Label(failureTitle, systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(message)
                    } actions: {
                        if let onRefresh {
                            Button("Try Again") {
                                Task { await onRefresh() }
                            }
                        }
                    }
                } else {
                    placeholder
                }
            }
            .containerRelativeFrame([.horizontal, .vertical])
        }
        .optionalRefreshable(action: onRefresh)
    }
}

/// Reusable list of videos, used for "See All" destinations and every library category.
struct VideoListView: View {
    private var player: PlayerManager { .shared }
    let title: LocalizedStringKey
    let videos: [Video]
    var onDelete: ((IndexSet) -> Void)?
    var onRefresh: (@Sendable () async -> Void)? = nil
    /// Which list this is, for one that can be put in the tab bar.
    var pinnable: PinnedList? = nil
    /// The first screen of its own tab, rather than one opened from Library or Home.
    var isTabRoot = false
    /// Shown as loading rather than empty until the first videos arrive.
    var isLoading = false
    /// Why the list couldn't be read, said in place of an empty one.
    var message: String? = nil
    @State private var filter = ""

    /// The videos the filter leaves, in the list's own order.
    private var shown: [Video] {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return videos }
        return videos.filter {
            $0.title.localizedStandardContains(query) || $0.channelTitle.localizedStandardContains(query)
        }
    }

    var body: some View {
        Group {
            if videos.isEmpty {
                EmptyListPage(isLoading: isLoading, failureTitle: "Couldn't Load Videos",
                              message: message, onRefresh: onRefresh) {
                    ContentUnavailableView(
                        "Nothing Here Yet",
                        systemImage: "tray",
                        description: Text("Videos you add will show up in this list.")
                    )
                }
            } else {
                List {
                    ForEach(shown) { video in
                        Button {
                            player.play(video, upNext: shown.after(video))
                        } label: {
                            VideoRowView(video: video)
                        }
                        .buttonStyle(.plain)
                        .videoContextMenu(video)
                    }
                    .onDelete(perform: onDelete.map { delete in
                        // Rows are counted in the filtered list; the store counts in its own.
                        { offsets in
                            let shown = shown
                            let ids = Set(offsets.map { shown[$0].id })
                            delete(IndexSet(videos.indices.filter { ids.contains(videos[$0].id) }))
                        }
                    })
                }
                .listStyle(.plain)
                .overlay {
                    if shown.isEmpty {
                        ContentUnavailableView.search(text: filter)
                    }
                }
                .listFilter($filter, prompt: "Filter by title or channel")
                .minimizesPlayerBarOnScroll()
                .optionalRefreshable(action: onRefresh)
            }
        }
        // The page rather than its list: one empty, or still loading, was left white.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .warmPage()
        .navigationTitle(title)
        .inlineNavigationBar(!isTabRoot)
        .toolbar {
            if let pinnable {
                ToolbarItem(placement: .primaryAction) {
                    PinListButton(list: pinnable)
                }
            }
            #if os(macOS)
            // Pulling to refresh has no counterpart on a Mac.
            if isTabRoot, let onRefresh {
                ToolbarItem(placement: .primaryAction) {
                    RefreshButton { await onRefresh() }
                }
            }
            #endif
        }
    }
}

/// Grid of subscribed channels.
struct SubscriptionsView: View {
    let channels: [Channel]
    /// Shown as loading rather than empty until the first list arrives.
    var isLoading = false
    /// Why the list couldn't be read, said in place of an empty one.
    var message: String? = nil
    var onRefresh: (@Sendable () async -> Void)? = nil
    @State private var filter = ""

    private var shown: [Channel] {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return channels }
        return channels.filter { $0.title.localizedStandardContains(query) }
    }

    /// As many columns as the width holds: three on a phone, more on an iPad or a Mac window,
    /// rather than three that leave a wide screen mostly gaps.
    private let columns = [GridItem(.adaptive(minimum: 100, maximum: 140), spacing: 16, alignment: .top)]

    var body: some View {
        Group {
            if channels.isEmpty {
                EmptyListPage(isLoading: isLoading, failureTitle: "Couldn't Load Subscriptions",
                              message: message, onRefresh: onRefresh) {
                    ContentUnavailableView(
                        "No Subscriptions",
                        systemImage: "person.2",
                        description: Text("Channels you follow on YouTube appear here.")
                    )
                }
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 20) {
                        ForEach(shown) { channel in
                            NavigationLink {
                                ChannelView(channelId: channel.id, initialChannel: channel)
                            } label: {
                                VStack(spacing: 8) {
                                    AvatarView(url: channel.thumbnailURL, size: 76)
                                        .artworkShadow()
                                    Text(channel.title)
                                        .font(.caption)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.center)
                                        .foregroundStyle(.primary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(Theme.Spacing.gutter)
                }
                .scrollIndicators(.hidden)
                .overlay {
                    if shown.isEmpty {
                        ContentUnavailableView.search(text: filter)
                    }
                }
                .listFilter($filter, prompt: "Filter channels")
                .minimizesPlayerBarOnScroll()
                .optionalRefreshable(action: onRefresh)
            }
        }
        // The page rather than its list: one empty, or still loading, was left white.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .warmPage()
        .navigationTitle("Subscriptions")
        .inlineNavigationBar()
    }
}

/// The signed-in account's playlists.
struct PlaylistsView: View {
    let playlists: [Playlist]
    /// Shown as loading rather than empty until the first list arrives.
    var isLoading = false
    /// Why the list couldn't be read, said in place of an empty one.
    var message: String? = nil
    var onRefresh: (@Sendable () async -> Void)? = nil
    @State private var filter = ""
    @AppStorage(PlaylistsSortOrder.storageKey) private var sortOrder = PlaylistsSortOrder.account

    /// Liked Videos has its own row, and the order the account keeps the rest in is only one of
    /// the ways to read them.
    private var displayedPlaylists: [Playlist] {
        sortOrder.sorted(playlists.filter { !$0.isLikedVideos })
    }

    private var shown: [Playlist] {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return displayedPlaylists }
        return displayedPlaylists.filter { $0.title.localizedStandardContains(query) }
    }

    var body: some View {
        Group {
            if displayedPlaylists.isEmpty {
                EmptyListPage(isLoading: isLoading, failureTitle: "Couldn't Load Playlists",
                              message: message, onRefresh: onRefresh) {
                    ContentUnavailableView(
                        "No Playlists",
                        systemImage: "music.note.list",
                        description: Text("Playlists you create or save on YouTube appear here.")
                    )
                }
            } else {
                List(shown) { playlist in
                    NavigationLink {
                        PlaylistDetailView(playlist: playlist)
                    } label: {
                        HStack(spacing: 12) {
                            ArtworkView(url: playlist.thumbnailURL)
                                .frame(width: Theme.Size.compactThumbnail, height: Theme.Size.compactThumbnail * 9 / 16)

                            VStack(alignment: .leading, spacing: 3) {
                                Text(playlist.title)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(2)
                                if let count = playlist.itemCount {
                                    Text("\(count) videos")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .contextMenu { PinListButton(list: .playlist(playlist)) }
                }
                .listStyle(.plain)
                .overlay {
                    if shown.isEmpty {
                        ContentUnavailableView.search(text: filter)
                    }
                }
                .listFilter($filter, prompt: "Filter playlists")
                .minimizesPlayerBarOnScroll()
                .optionalRefreshable(action: onRefresh)
            }
        }
        // The page rather than its list: one empty, or still loading, was left white.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .warmPage()
        .navigationTitle("Playlists")
        .inlineNavigationBar()
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if displayedPlaylists.count > 1 {
                    SortMenu(selection: $sortOrder) { $0.label }
                }
            }
        }
    }
}

/// A playlist as a card, the shape of a video's in a feed: its artwork, with how many videos it
/// holds where a video shows its length, and its title.
struct PlaylistCardView: View {
    let playlist: Playlist

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ArtworkView(
                url: playlist.thumbnailURL,
                duration: playlist.itemCount.map { String(localized: "\($0) videos") },
                cornerRadius: Theme.Radius.card
            )
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .artworkShadow()

            Label {
                Text(playlist.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            } icon: {
                Image(systemName: "list.and.film")
                    .foregroundStyle(.secondary)
            }
        }
        .contentShape(.rect)
    }
}

/// Videos inside a playlist, fetched via `playlistItems.list` (1 quota unit).
struct PlaylistDetailView: View {
    private var player: PlayerManager { .shared }
    @StateObject private var viewModel: PlaylistViewModel
    @AppStorage(PlaylistVideosSortOrder.storageKey) private var sortOrder = PlaylistVideosSortOrder.playlist

    /// `refreshesDetails` for a playlist remembered from another time, whose name, artwork and
    /// count may have changed since.
    init(playlist: Playlist, refreshesDetails: Bool = false) {
        _viewModel = StateObject(wrappedValue: PlaylistViewModel(
            playlist: playlist, refreshesDetails: refreshesDetails
        ))
    }

    /// What the list it came from said — or, opened from a link, what the API has said since.
    private var playlist: Playlist { viewModel.playlist }

    /// The videos in the order asked for: what the list shows, and the order Play, Shuffle and
    /// the queue behind a tapped video follow.
    private var videos: [Video] { sortOrder.sorted(viewModel.videos) }

    /// Puts the chosen order into practice.
    ///
    /// The dates and view counts it may be made of are fetched when they are missing: a playlist
    /// read from the website carries neither. For an order the listener has just picked the rest
    /// of the list comes with them, since the most viewed video of a playlist is rarely on its
    /// first page; an order remembered from last time takes what has loaded so far, which is what
    /// the list showed before it existed.
    private func applySort(loadingWholeList: Bool) async {
        guard sortOrder != .playlist else { return }
        if sortOrder.needsDetails { await viewModel.fillInDetails() }
        if loadingWholeList { await viewModel.loadAll() }
    }

    /// Reads the playlist again. What comes replaces the list with what the page knows — titles
    /// and thumbnails — so the order has to be put back into practice.
    private func loadFromTheStart() async {
        await viewModel.load()
        await applySort(loadingWholeList: false)
    }

    var body: some View {
        Group {
            if viewModel.videos.isEmpty, let message = viewModel.errorMessage {
                ContentUnavailableView {
                    Label("Couldn't Load Playlist", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message)
                } actions: {
                    Button("Try Again") {
                        Task { await loadFromTheStart() }
                    }
                }
            } else if viewModel.videos.isEmpty, !viewModel.hasLoaded {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    Section {
                        PlaylistHeaderView(
                            playlist: playlist,
                            videoCount: videos.count,
                            isPreparing: viewModel.isLoadingAll || viewModel.isFillingDetails,
                            onPlay: {
                                Task {
                                    await viewModel.loadAll()
                                    if let first = videos.first {
                                        player.play(first, upNext: videos.after(first))
                                    }
                                }
                            },
                            onShuffle: {
                                Task {
                                    await viewModel.loadAll()
                                    let shuffled = videos.shuffled()
                                    if let first = shuffled.first {
                                        player.play(first, upNext: Array(shuffled.dropFirst()))
                                    }
                                }
                            }
                        )
                        .listRowInsets(EdgeInsets())
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                    }

                    Section {
                        if videos.isEmpty && !viewModel.isLoading {
                            Text("This playlist has no videos.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.vertical, 24)
                                .listRowSeparator(.hidden)
                        } else {
                            ForEach(videos) { video in
                                Button {
                                    player.play(video, upNext: videos.after(video))
                                } label: {
                                    VideoRowView(video: video)
                                }
                                .buttonStyle(.plain)
                                .videoContextMenu(video)
                            }

                            if viewModel.canLoadMore {
                                LoadMoreFooter(
                                    error: viewModel.loadMoreError,
                                    trigger: viewModel.videos.count
                                ) {
                                    await viewModel.loadMore()
                                }
                                .listRowSeparator(.hidden)
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .minimizesPlayerBarOnScroll()
                .refreshable { await loadFromTheStart() }
            }
        }
        .warmPage()
        .navigationTitle(playlist.title.isEmpty ? String(localized: "Playlist") : playlist.title)
        .inlineNavigationBar()
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                PinListButton(list: .playlist(playlist))
            }
            ToolbarItem(placement: .primaryAction) {
                if videos.count > 1 {
                    SortMenu(selection: $sortOrder) { $0.label }
                }
            }
            #if os(macOS)
            ToolbarItem(placement: .primaryAction) {
                RefreshButton { await loadFromTheStart() }
            }
            #endif
        }
        .onChange(of: sortOrder) { _, _ in
            Task { await applySort(loadingWholeList: true) }
        }
        .onChange(of: viewModel.playlist, initial: true) { _, playlist in
            PinnedListStore.shared.update(playlist)
        }
        .task {
            if !viewModel.hasLoaded { await viewModel.load() }
            await applySort(loadingWholeList: false)
        }
    }
}

struct PlaylistHeaderView: View {
    let playlist: Playlist
    let videoCount: Int
    /// True while the rest of the list is fetched — before playing it, or before sorting it.
    var isPreparing = false
    let onPlay: () -> Void
    let onShuffle: () -> Void
    @State private var isDescriptionExpanded = false

    var body: some View {
        VStack(spacing: 12) {
            ArtworkView(url: playlist.thumbnailURL, cornerRadius: Theme.Radius.card)
                .frame(width: 176, height: 99)
                .artworkShadow()

            VStack(spacing: 4) {
                Text(playlist.title)
                    .font(.title2.bold())
                    .multilineTextAlignment(.center)
                    .lineLimit(2)

                HStack(spacing: 6) {
                    if let channel = playlist.channelTitle, !channel.isEmpty {
                        Text(channel)
                        Text("•")
                    }
                    let count = playlist.itemCount ?? videoCount
                    if count > 0 {
                        Text("\(count) videos")
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)

                if !playlist.description.isEmpty {
                    Text(playlist.description)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(isDescriptionExpanded ? nil : 2)
                        .multilineTextAlignment(.center)
                        .padding(.top, 2)
                        .onTapGesture {
                            withAnimation(.snappy) {
                                isDescriptionExpanded.toggle()
                            }
                        }
                }
            }
            .padding(.horizontal, Theme.Spacing.gutter)

            if videoCount > 0 {
                HStack(spacing: 12) {
                    Button(action: onPlay) {
                        // In a List row a Label draws its icon in the accent color rather than in the
                        // button style's foreground, which on the prominent button's accent fill
                        // leaves it invisible.
                        Label {
                            Text("Play")
                        } icon: {
                            Image(systemName: "play.fill")
                                .foregroundStyle(.white)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)

                    Button(action: onShuffle) {
                        Label("Shuffle", systemImage: "shuffle")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
                .disabled(isPreparing)
                .overlay {
                    if isPreparing { ProgressView() }
                }
                .font(.headline)
                .controlSize(.large)
                .padding(.horizontal, Theme.Spacing.gutter)
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
    }
}

#Preview {
    NavigationStack {
        VideoListView(title: "Favorites", videos: [.preview])
    }
    .environmentObject(LibraryStore.shared)
    .environmentObject(WatchLaterStore.shared)
}


private extension View {
    @ViewBuilder
    func optionalRefreshable(action: (@Sendable () async -> Void)?) -> some View {
        if let action {
            self.refreshable(action: action)
        } else {
            self
        }
    }
}
