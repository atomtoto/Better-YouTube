import SwiftUI

@MainActor
final class SearchViewModel: ObservableObject {
    /// The text to put in the field, when the screen — a recent search tapped, Siri, a link — is
    /// the one choosing it, and an empty one to clear it.
    ///
    /// What is *typed* is the field's own, and never travels through here: announced on every
    /// key, the text drew the whole search screen again, results and all, which laid the list out
    /// under the finger on every character. See `SearchField`.
    @Published private(set) var fieldText = FieldText(text: "", serial: 0)

    /// A text for the field, and a serial: putting the same text in twice — tapping the recent
    /// search already in the field, clearing a field already empty — is still something the field
    /// has to hear.
    struct FieldText: Equatable {
        var text: String
        var serial: Int
    }

    /// What is in the field, as far as the model knows. Written silently with every key — never
    /// announced, or it would draw the screen again — only so that the field finds its text where
    /// it left it when the screen hands it a new one: a tab switched, a demo begun or ended.
    private(set) var query: String = ""

    /// Puts a text in the field: a recent search to edit, and `""` to empty it.
    func putInField(_ text: String) {
        query = text
        fieldSerial &+= 1
        fieldText = FieldText(text: text, serial: fieldSerial)
    }

    /// The pages open over the search: a channel from the results, or what a pasted link names.
    @Published var path = NavigationPath()
    @Published private(set) var results: [SearchResult] = []
    /// The avatars of the results' channels, by channel ID.
    @Published private(set) var avatars: [String: URL] = [:]
    @Published private(set) var isSearching = false
    @Published private(set) var hasSearched = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var isLoadingMore = false
    @Published private(set) var loadMoreError: String?
    /// Whether what a pasted link names is being looked up.
    @Published private(set) var isOpeningLink = false
    @Published var linkError: String?
    /// Goes up each time the field has done its part: a search is on its way, or a link is being
    /// opened. That is when the keyboard should make way for what comes next.
    @Published private(set) var submissions = 0
    /// Sort order, length and upload date. Changing them re-runs the search on screen, or the one
    /// on its way there, the way YouTube's own filter sheet does.
    @Published var filters = SearchFilters() {
        didSet { if filters != oldValue { runAgain() } }
    }

    /// What YouTube suggests for the text in the field, fetched as you type. Empty when that is
    /// turned off, or when the field holds a link.
    @Published private(set) var remoteSuggestions: [String] = []
    /// The text last searched for or opened, while the field still holds it. Suggestions step
    /// aside for its results until the text is edited again.
    @Published private(set) var submittedQuery: String?

    /// Whether the field asks YouTube for suggestions as you type. On by default; Settings →
    /// Library turns it off.
    nonisolated static let remoteSuggestionsKey = Preferences.Key.searchYouTubeSuggestions.rawValue

    nonisolated static var suggestsFromYouTube: Bool {
        UserDefaults.standard.object(forKey: remoteSuggestionsKey) as? Bool ?? true
    }

    /// A search as it was asked for. What comes back is only taken while it is still the search on
    /// screen, and its further pages are asked for just as the first was, whatever has become of
    /// the field and the filters since.
    private struct Search {
        let id: Int
        let text: String
        let filters: SearchFilters
        let date = Date()
    }

    private let service: YouTubeAPIService
    private let recents: RecentSearchStore
    private let suggest: @Sendable (String) async throws -> [String]
    private var searchTask: Task<Void, Never>?
    private var suggestionTask: Task<Void, Never>?
    private var linkTask: Task<Void, Never>?
    /// The search on screen, or on its way there.
    private var current: Search?
    private var nextPageToken: String?
    /// How many of the results came with the first page.
    private var firstPageCount = 0
    /// Counts the texts put in the field, so the field hears each one — see `FieldText`.
    private var fieldSerial = 0

    init(
        service: YouTubeAPIService = .shared,
        recents: RecentSearchStore? = nil,
        suggest: @escaping @Sendable (String) async throws -> [String] = { try await YouTubeSuggestions.fetch(for: $0) }
    ) {
        self.service = service
        self.recents = recents ?? .shared
        self.suggest = suggest
    }

    var videos: [Video] { results.compactMap(\.video) }

    /// The channels to show above the videos: the first page's, when YouTube puts one before any
    /// video, as it does when the search is for its name. Further pages only add below, so that
    /// the list doesn't move under the reader.
    var topChannels: [Channel] {
        guard results.first?.channel != nil else { return [] }
        return results.prefix(firstPageCount).compactMap(\.channel)
    }

    /// The channels to show after the videos.
    var otherChannels: [Channel] {
        let top = Set(topChannels.map(\.id))
        return results.compactMap(\.channel).filter { !top.contains($0.id) }
    }

    /// The search on screen, for the list to start from the top with each.
    var searchID: Int? { current?.id }

    /// More results exist for the search on screen. Each further page is another of the day's
    /// hundred searches, so the screen asks for one with a button rather than as you scroll.
    var canLoadMore: Bool { nextPageToken != nil }

    /// Whether typing is what comes next: there is no search on screen or on its way, and what the
    /// field holds, if anything, hasn't been asked for.
    var isReadyToType: Bool { current == nil && !isOpeningLink && submittedQuery == nil }

    /// The query as a YouTube link, if it is one — which Search opens rather than searches for.
    func link(for text: String) -> YouTubeLink? { YouTubeLink(string: text) }

    /// Puts a text in the field and does with it what the Search key would: a suggestion or a
    /// recent search tapped here, or one asked for by Siri, Shortcuts or a link.
    func search(term: String) {
        putInField(term)
        submitOrOpen(term)
    }

    /// Runs the search on screen again, after it failed or under other filters — for what the
    /// field says now, should it have been edited since.
    func runAgain() {
        guard let current else { return }
        let typed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        run(typed.isEmpty || link(for: typed) != nil ? current.text : typed)
    }

    /// What the field's Search key does: opens a pasted link, or searches for the text.
    ///
    /// Searching is explicit — there are only so many a day — so it runs when you submit, never
    /// while you type.
    func submitOrOpen(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // On its way already: a suggestion chosen with the arrows and the Return key of a Mac is
        // submitted once by itself, and once more by the field.
        if isSearching || isOpeningLink, trimmed == submittedQuery { return }
        if let link = link(for: trimmed) {
            setSubmittedQuery(trimmed)
            open(link)
        } else if !trimmed.isEmpty {
            run(trimmed)
        }
    }

    /// Follows the field as it changes. Emptying it — its clear button, or Cancel — clears the
    /// results with it; anything else is new text to suggest completions for.
    ///
    /// Nothing is announced while you type unless what the suggestions offer changes with it, so
    /// the results behind the field are left where they are.
    func typed(_ text: String) {
        query = text
        if text.isEmpty {
            clear()
        } else if text.trimmingCharacters(in: .whitespacesAndNewlines) != submittedQuery {
            setSubmittedQuery(nil)
            fetchSuggestions(for: text)
        }
    }

    /// The suggestions to offer under the field: the recent searches that match first, then
    /// YouTube's. None once the text has been searched for, or when it is a link.
    func suggestions(for text: String, recents terms: [String]) -> [SearchSuggestion] {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty, link(for: typed) == nil, submittedQuery == nil else { return [] }
        return SearchSuggestion.list(for: typed, recents: terms, remote: remoteSuggestions)
    }

    private func clear() {
        searchTask?.cancel()
        searchTask = nil
        suggestionTask?.cancel()
        suggestionTask = nil
        stopOpeningLink()
        setRemoteSuggestions([])
        setSubmittedQuery(nil)
        putInField("")
        current = nil
        emptyResults()
        // The cancelled search returns without touching state, so this is the only place left
        // to say it stopped — otherwise clearing mid-search leaves a spinner up for good.
        isSearching = false
    }

    /// Starts Search over, for a library that isn't the one it was used with: a demo begun or
    /// ended, or the app reset.
    func reset() {
        clear()
        filters = SearchFilters()
        path = NavigationPath()
        linkError = nil
    }

    private func emptyResults() {
        results = []
        firstPageCount = 0
        nextPageToken = nil
        hasSearched = false
        errorMessage = nil
        isLoadingMore = false
        loadMoreError = nil
    }

    /// Announce only what actually changes: what the field suggests is drawn again on every one
    /// of these, results and all.
    private func setRemoteSuggestions(_ suggestions: [String]) {
        if remoteSuggestions != suggestions { remoteSuggestions = suggestions }
    }

    private func setSubmittedQuery(_ text: String?) {
        if submittedQuery != text { submittedQuery = text }
    }

    func loadMore() async {
        guard let search = current, let token = nextPageToken, !isLoadingMore else { return }
        isLoadingMore = true
        loadMoreError = nil
        do {
            let page = try await service.search(
                query: search.text, filters: search.filters, now: search.date, pageToken: token
            )
            // Another search may have started meanwhile: the list, and the button's spinner, are
            // that one's now.
            guard isCurrent(search) else { return }
            isLoadingMore = false
            await fillInChannels(of: add(page), for: search)
        } catch {
            guard isCurrent(search) else { return }
            isLoadingMore = false
            loadMoreError = error.localizedDescription
        }
    }

    /// Takes a page into the list, and returns what it added. YouTube gives the same result twice
    /// now and then, and the list holds each once.
    private func add(_ page: Page<SearchResult>) -> [SearchResult] {
        var known = Set(results.map(\.id))
        let new = page.items.filter { known.insert($0.id).inserted }
        results += new
        // A page with nothing new is the end, whatever its token says: going on would spend one
        // search after another on nothing.
        nextPageToken = new.isEmpty ? nil : page.nextPageToken
        return new
    }

    /// Fills in what a search leaves out: the avatar beside each video, and how many subscribers
    /// a channel has. 1 unit a page. The results are complete enough without it, so a failure
    /// goes unsaid.
    private func fillInChannels(of new: [SearchResult], for search: Search) async {
        let ids = Set(new.compactMap { $0.channel?.id ?? $0.video?.channelId }.filter { !$0.isEmpty })
        guard !ids.isEmpty, let found = try? await service.channels(ids: Array(ids)), isCurrent(search)
        else { return }
        let channels = Dictionary(found.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let pictures = channels.compactMapValues(\.thumbnailURL)
        ChannelAvatarCache.shared.setAvatarURLs(pictures)
        avatars.merge(pictures) { _, new in new }
        results = results.map { result in
            result.channel.flatMap { channels[$0.id] }.map(SearchResult.channel) ?? result
        }
    }

    // MARK: - Links

    /// A pasted link goes straight to what it names — one unit at most, against one of the day's
    /// hundred searches, and exactly the thing that was shared.
    private func open(_ link: YouTubeLink) {
        stopOpeningLink()
        submissions += 1
        isOpeningLink = true
        linkTask = Task {
            do {
                try await follow(link)
            } catch {
                if !Task.isCancelled { linkError = error.localizedDescription }
            }
            if !Task.isCancelled { isOpeningLink = false }
        }
    }

    private func follow(_ link: YouTubeLink) async throws {
        switch link {
        case .video(let id, let start):
            await PlayerManager.shared.open(videoId: id, startTime: start)
        case .playlist(let id):
            show(Playlist(id: id, title: "", description: "", thumbnailURL: nil))
        case .channel(let id):
            show(Channel(id: id, title: "", description: "", thumbnailURL: nil))
        case .handle(let handle):
            let channel = try await service.channel(handle: handle)
            // The field was cleared, or something else asked for, while YouTube was looking.
            guard !Task.isCancelled else { return }
            if let channel {
                show(channel)
            } else {
                linkError = String(localized: "YouTube has no channel called \(handle).")
            }
        }
    }

    /// Opens a page over the search.
    private func show(_ page: some Hashable & Codable) {
        uncover()
        path.append(page)
    }

    /// Puts the player away if it is open. A Mac's toolbar keeps the field in reach over a video,
    /// and what was asked for there came up behind it.
    private func uncover() {
        if PlayerManager.shared.isExpanded { PlayerManager.shared.collapse() }
    }

    private func stopOpeningLink() {
        linkTask?.cancel()
        linkTask = nil
        isOpeningLink = false
    }

    // MARK: - Suggestions

    /// Asks YouTube what people search for that starts this way, once typing pauses. Free of
    /// quota — it is the suggestion service YouTube's own search box uses, not the Data API.
    private func fetchSuggestions(for text: String) {
        suggestionTask?.cancel()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.suggestsFromYouTube, !trimmed.isEmpty, link(for: trimmed) == nil else {
            setRemoteSuggestions([])
            return
        }
        // The demo can only find what its catalogue holds, so it suggests from there.
        if DemoMode.isRunning {
            setRemoteSuggestions(DemoCatalog.shared.suggestions(for: trimmed))
            return
        }
        suggestionTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let fetched = (try? await suggest(trimmed)) ?? []
            guard !Task.isCancelled else { return }
            setRemoteSuggestions(fetched)
        }
    }

    // MARK: - Searching

    private func run(_ text: String) {
        searchTask?.cancel()
        suggestionTask?.cancel()
        stopOpeningLink()
        setSubmittedQuery(text)
        setRemoteSuggestions([])
        submissions += 1
        let search = Search(id: submissions, text: text, filters: filters)
        current = search
        // The last search's results leave at once. Left up until the new ones came, they passed
        // for them — and for good when the new search failed, which then never said so.
        emptyResults()
        // They are at the bottom of the stack, and a search asked for from outside the app can
        // find a channel open over them.
        if !path.isEmpty { path = NavigationPath() }
        uncover()
        // Said here rather than once the task gets to run: a screen appearing in between would
        // take Search for unused, and raise the keyboard over the results to come.
        isSearching = true
        searchTask = Task { await perform(search) }
    }

    private func perform(_ search: Search) async {
        do {
            let page = try await service.search(
                query: search.text, filters: search.filters, now: search.date, pageToken: nil
            )
            guard isCurrent(search) else { return }
            isSearching = false
            hasSearched = true
            recents.record(search.text)
            let new = add(page)
            firstPageCount = new.count
            await fillInChannels(of: new, for: search)
        } catch {
            guard isCurrent(search) else { return }
            isSearching = false
            hasSearched = true
            errorMessage = error.localizedDescription
        }
    }

    private func isCurrent(_ search: Search) -> Bool { search.id == current?.id }
}

private extension SearchResult {
    var video: Video? {
        if case .video(let video) = self { video } else { nil }
    }

    var channel: Channel? {
        if case .channel(let channel) = self { channel } else { nil }
    }
}

/// One line under the search field.
struct SearchSuggestion: Identifiable, Hashable {
    let text: String
    /// One of your own recent searches, rather than one of YouTube's.
    let isRecent: Bool

    var id: String { text }

    /// Up to three recent searches that match, then YouTube's suggestions, as many in all as fit
    /// above a phone's keyboard. Each is there once, and what is typed already isn't.
    static func list(for typed: String, recents: [String], remote: [String]) -> [SearchSuggestion] {
        var offered: Set = [typed.lowercased()]
        var list: [SearchSuggestion] = []
        for term in recents where list.count < 3 && term.localizedStandardContains(typed) {
            guard offered.insert(term.lowercased()).inserted else { continue }
            list.append(SearchSuggestion(text: term, isRecent: true))
        }
        for term in remote where list.count < 8 {
            guard offered.insert(term.lowercased()).inserted else { continue }
            list.append(SearchSuggestion(text: term, isRecent: false))
        }
        return list
    }
}

/// YouTube's search suggestions — the completions its own search box offers.
///
/// They come from Google's suggestion service rather than the Data API, so they cost no quota
/// and need no key, but they are not an official, documented interface: if it changes, the field
/// simply offers your recent searches alone. The session keeps no cookies, so what you type is
/// not tied to anything else.
enum YouTubeSuggestions {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 5
        return URLSession(configuration: configuration)
    }()

    static func fetch(for query: String, locale: Locale = .current) async throws -> [String] {
        var components = URLComponents(string: "https://suggestqueries.google.com/complete/search")!
        components.setQuery([
            URLQueryItem(name: "client", value: "firefox"),
            URLQueryItem(name: "ds", value: "yt"),
            URLQueryItem(name: "ie", value: "utf-8"),
            URLQueryItem(name: "oe", value: "utf-8"),
            URLQueryItem(name: "hl", value: locale.language.languageCode?.identifier ?? "en"),
            URLQueryItem(name: "gl", value: locale.youTubeRegionCode ?? "US"),
            URLQueryItem(name: "q", value: query)
        ])
        let (data, _) = try await session.data(from: components.url!)
        return parse(data)
    }

    /// The response is a JSON array: the query, then the list of suggestions, then extras this
    /// app has no use for.
    static func parse(_ data: Data) -> [String] {
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [Any],
              array.count > 1,
              let suggestions = array[1] as? [String]
        else { return [] }
        return suggestions
    }
}
