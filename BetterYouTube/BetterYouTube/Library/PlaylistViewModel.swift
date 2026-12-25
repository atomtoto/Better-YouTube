import Foundation

@MainActor
final class PlaylistViewModel: ObservableObject {
    /// The playlist as last known: what the list it was picked from said, or — for one opened
    /// from a link, which arrives as a bare ID — what the Data API says once asked.
    @Published private(set) var playlist: Playlist
    @Published private(set) var videos: [Video] = []
    @Published private(set) var isLoading = false
    /// Whether the list has come, or its first page. Until then there is no telling an empty
    /// playlist from one still loading.
    @Published private(set) var hasLoaded = false
    @Published private(set) var isLoadingMore = false
    @Published private(set) var errorMessage: String?
    /// Why the next page didn't arrive. Kept apart from `errorMessage`, which replaces the list.
    @Published private(set) var loadMoreError: String?
    /// True while Play, Shuffle or a sort fetch the rest of the list first.
    @Published private(set) var isLoadingAll = false
    /// True while the dates and view counts are being filled in.
    @Published private(set) var isFillingDetails = false

    /// How many further pages Play and Shuffle fetch at most: with the first, a thousand videos,
    /// for twenty quota units.
    static let maxExtraPages = 19

    /// The Data API's handle on the next page; nil when the list is complete.
    private var nextPageToken: String?
    /// The load under way, if any.
    private var firstLoad: Task<Void, Never>?
    private let service: YouTubeAPIService
    /// Whether what the playlist was opened with is asked for again, for one kept from before.
    private let refreshesDetails: Bool

    var canLoadMore: Bool { nextPageToken != nil }

    init(playlist: Playlist, service: YouTubeAPIService = .shared, refreshesDetails: Bool = false) {
        self.playlist = playlist
        self.service = service
        self.refreshesDetails = refreshesDetails
    }

    func load() async {
        // Shared, as Home's are: a page left while it loads, and come back to, waits for the same
        // load, rather than finding it given up on.
        if let firstLoad { return await firstLoad.value }
        isLoading = true
        let task = Task {
            await loadFromTheStart()
            isLoading = false
            firstLoad = nil
        }
        firstLoad = task
        await task.value
    }

    private func loadFromTheStart() async {
        errorMessage = nil
        loadMoreError = nil
        if playlist.title.isEmpty || refreshesDetails, let details = try? await service.playlist(id: playlist.id) {
            playlist = playlist.updated(with: details)
        }
        do {
            // The website hands back the whole list, saved and private playlists included. Public
            // ones remain readable with the stable API if the website changes.
            if YouTubeWebSession.shared.isSignedIn,
               let listed = try? await YouTubeWebPlaylistService.shared.videos(inPlaylist: playlist.id) {
                videos = Self.eachOnce(listed)
                nextPageToken = nil
            } else {
                try await loadFirstPage()
            }
            hasLoaded = true
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// The next fifty, when the list goes on. It used to stop at the first fifty, with nothing
    /// to say that there were more.
    func loadMore() async {
        guard let token = nextPageToken, !isLoadingMore, !isLoading else { return }
        isLoadingMore = true
        loadMoreError = nil
        do {
            let page = try await service.videos(inPlaylist: playlist.id, pageToken: token)
            videos = Self.eachOnce(videos + page.items)
            nextPageToken = page.nextPageToken
        } catch {
            loadMoreError = error.localizedDescription
        }
        isLoadingMore = false
    }

    /// The rest of the list, for Play and Shuffle — which mean the whole playlist, not the part
    /// that happens to have been scrolled through. Stops at the first failure: playing what is
    /// there beats playing nothing.
    func loadAll() async {
        guard !isLoadingAll else { return }
        isLoadingAll = true
        defer { isLoadingAll = false }
        for _ in 0..<Self.maxExtraPages {
            // A page the list itself asked for may already be on its way; it is the next one.
            while isLoadingMore { try? await Task.sleep(for: .milliseconds(50)) }
            guard canLoadMore, loadMoreError == nil else { break }
            await loadMore()
        }
    }

    private func loadFirstPage() async throws {
        let page = try await service.videos(inPlaylist: playlist.id, pageToken: nil)
        videos = Self.eachOnce(page.items)
        nextPageToken = page.nextPageToken
    }

    /// A playlist can hold the same video more than once, and a list on screen can't: it goes by
    /// the video, and draws the wrong row for one it finds twice.
    private static func eachOnce(_ videos: [Video]) -> [Video] {
        var known: Set<String> = []
        return videos.filter { known.insert($0.id).inserted }
    }

    /// Fills in what the website's page doesn't say: when each video was published, and how many
    /// views it has — the two things the orders by date and by views are made of. Without them
    /// every video in a playlist read from the site has nothing to be sorted by, and those orders
    /// left the list exactly as it was.
    ///
    /// Asked for only when one of those orders is chosen, because it costs a quota unit per fifty
    /// videos, and a playlist opened to be played needs none of it. The list keeps the order it
    /// came in: this fills blanks, it doesn't reorder, and a video the API doesn't return — deleted
    /// or private — stays as the page described it.
    func fillInDetails() async {
        guard !isFillingDetails,
              videos.contains(where: { $0.publishedAt == nil || $0.viewCount == nil }) else { return }
        isFillingDetails = true
        defer { isFillingDetails = false }
        let ids = videos.map(\.id)
        guard let detailed = try? await service.videos(ids: ids), !detailed.isEmpty else { return }
        let byId = Dictionary(detailed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        videos = videos.map { byId[$0.id] ?? $0 }
    }
}
