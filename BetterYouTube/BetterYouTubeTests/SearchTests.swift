import Foundation
import SwiftUI
import Testing
@testable import BetterYouTube

/// Search from the field to the results, over the canned API of `YouTubeAPIServiceTests`: what is
/// asked for and when, whose answer ends up on screen, and what is left of a search once another,
/// or a link, has taken its place.
@MainActor
struct SearchTests {
    private let stub = StubAPI()
    private let scratch: ScratchDefaults
    private let recents: RecentSearchStore
    private let search: SearchViewModel

    init() throws {
        scratch = try ScratchDefaults()
        recents = RecentSearchStore(defaults: scratch.defaults)
        search = SearchViewModel(service: stub.service, recents: recents, suggest: { ["\($0) one", "\($0) two"] })
    }

    // MARK: One search after another

    @Test("a new search takes the last one's results down, and says so when it fails")
    func failedSecondSearch() async throws {
        answerSearches { $0.query["q"] == "first" ? Fixture.search(videos: ["v1"], channels: [], next: "P2") : Fixture.error(status: 500, message: "Nope") }

        search.search(term: "first")
        try await finished()
        #expect(search.videos.map(\.id) == ["v1"])
        #expect(search.canLoadMore)

        search.search(term: "second")
        #expect(search.isSearching)
        #expect(search.results.isEmpty)
        #expect(!search.canLoadMore)
        try await finished()
        #expect(search.results.isEmpty)
        #expect(search.errorMessage == "Nope")
        #expect(recents.terms == ["first"])

        answerSearches { _ in Fixture.search(videos: ["v2"], channels: [], next: nil) }
        search.runAgain()
        #expect(search.errorMessage == nil)
        try await finished()
        #expect(search.videos.map(\.id) == ["v2"])
        #expect(asked("search").last?.query["q"] == "second")
        #expect(recents.terms == ["second", "first"])
    }

    @Test("of two searches in a row, the last one is answered, whichever comes back first")
    func overtakenSearch() async throws {
        let slow = Gate()
        answerSearches { request in
            guard request.query["q"] == "slow" else { return Fixture.search(videos: ["fast"], channels: [], next: nil) }
            slow.wait()
            return Fixture.search(videos: ["slow"], channels: [], next: nil)
        }

        search.search(term: "slow")
        try await until { asked("search").count == 1 }
        search.search(term: "fast")
        try await finished()
        slow.open()
        try await Task.sleep(for: .milliseconds(100))

        #expect(search.videos.map(\.id) == ["fast"])
        #expect(recents.terms == ["fast"])
    }

    @Test("what is on its way already isn't asked for twice, and can be asked for again after")
    func submittedTwice() async throws {
        answerSearches { _ in Fixture.search(videos: ["v1"], channels: [], next: nil) }
        search.search(term: "nasa")
        search.submitOrOpen("nasa")
        #expect(search.submissions == 1)
        try await finished()
        #expect(asked("search").count == 1)
        search.submitOrOpen("nasa ")
        try await finished()
        #expect(asked("search").count == 2)

        let link = "https://www.youtube.com/channel/UCBR8-60-B28hp2BmDPdntcQ"
        search.submitOrOpen(link)
        search.submitOrOpen(link)
        try await opened()
        #expect(search.path.count == 1)
        search.submitOrOpen(link)
        try await opened()
        #expect(search.path.count == 2)
    }

    @Test("a filter changed while a search is on its way applies to that search")
    func filterDuringSearch() async throws {
        let unfiltered = Gate()
        answerSearches { request in
            guard request.query["order"] == nil else { return Fixture.search(videos: ["newest"], channels: [], next: nil) }
            unfiltered.wait()
            return Fixture.search(videos: ["best"], channels: [], next: nil)
        }

        search.search(term: "news")
        try await until { asked("search").count == 1 }
        search.filters.order = .date
        try await finished()
        unfiltered.open()
        try await Task.sleep(for: .milliseconds(100))

        #expect(search.videos.map(\.id) == ["newest"])
        #expect(asked("search").map(\.query["q"]) == ["news", "news"])
    }

    @Test("a filter searches for what the field says, unless that is a link")
    func filterAfterEditing() async throws {
        answerSearches { _ in Fixture.search(videos: ["v1"], channels: [], next: nil) }
        search.filters.duration = .long
        #expect(asked("search").isEmpty)

        search.search(term: "nasa")
        try await finished()
        search.typed("nasa moon")
        search.filters.order = .date
        try await finished()
        #expect(asked("search").last?.query["q"] == "nasa moon")
        #expect(asked("search").last?.query["videoDuration"] == "long")

        search.typed("@NASA")
        search.filters.order = .viewCount
        try await finished()
        #expect(asked("search").last?.query["q"] == "nasa moon")
    }

    @Test("emptying the field forgets the search, even one on its way")
    func clearing() async throws {
        let gate = Gate()
        answerSearches { _ in
            gate.wait()
            return Fixture.search(videos: ["v1"], channels: [], next: nil)
        }

        search.search(term: "nasa")
        try await until { asked("search").count == 1 }
        search.typed("")
        #expect(!search.isSearching)
        gate.open()
        try await Task.sleep(for: .milliseconds(100))

        #expect(search.results.isEmpty)
        #expect(!search.hasSearched)
        #expect(search.isReadyToType)
        #expect(recents.terms.isEmpty)
    }

    @Test("the keyboard is for what is still to be asked for: not for results, nor a link once opened")
    func readyToType() async throws {
        answerSearches { _ in Fixture.search(videos: ["v1"], channels: [], next: nil) }
        stub.respond(to: "channels") { _ in Fixture.channels(["UC7"]) }
        #expect(search.isReadyToType)
        search.typed("@NAS")
        #expect(search.isReadyToType)

        search.typed("@NASA")
        search.submitOrOpen("@NASA")
        #expect(!search.isReadyToType)
        try await opened()
        #expect(!search.isReadyToType)
        search.typed("nasa")
        #expect(search.isReadyToType)

        search.submitOrOpen("nasa")
        #expect(!search.isReadyToType)
        try await finished()
        search.typed("nasa moon")
        #expect(!search.isReadyToType)
        search.typed("")
        #expect(search.isReadyToType)
    }

    @Test("starting over leaves nothing of the last library's search, and asks for nothing")
    func reset() async throws {
        answerSearches { _ in Fixture.search(videos: ["v1"], channels: [], next: "P2") }
        search.search(term: "nasa")
        try await finished()
        search.filters.order = .date
        try await finished()
        search.path.append(channel("UC1"))

        search.reset()

        #expect(search.results.isEmpty)
        #expect(search.filters.isDefault)
        #expect(search.path.isEmpty)
        #expect(search.isReadyToType)
        #expect(!search.isSearching)
        try await Task.sleep(for: .milliseconds(50))
        #expect(asked("search").count == 2)
    }

    // MARK: Further pages

    @Test("a further page is asked for just as the first was, whatever has changed since")
    func laterPages() async throws {
        answerSearches { request in
            request.query["pageToken"] == nil
                ? Fixture.search(videos: ["v1", "v2"], channels: [], next: "P2")
                : Fixture.search(videos: ["v2", "v3", "v3"], channels: [], next: nil)
        }
        search.filters.uploadDate = .week
        search.search(term: "nasa")
        try await finished()
        search.typed("nasa moon")
        // Long enough for "this week" to start at another second.
        try await Task.sleep(for: .milliseconds(1100))
        await search.loadMore()

        let pages = asked("search")
        #expect(pages.count == 2)
        #expect(pages[1].query["pageToken"] == "P2")
        #expect(pages[1].query.filter { $0.key != "pageToken" } == pages[0].query)
        #expect(search.videos.map(\.id) == ["v1", "v2", "v3"])
        #expect(!search.canLoadMore)
    }

    @Test("a page with nothing new is the last, whatever its token says")
    func emptyPage() async throws {
        answerSearches { _ in Fixture.search(videos: ["v1", "v1"], channels: ["UC2"], next: "MORE") }
        search.search(term: "nasa")
        try await finished()
        #expect(search.results.map(\.id) == ["video-v1", "channel-UC2"])
        #expect(search.canLoadMore)

        await search.loadMore()
        #expect(search.results.count == 2)
        #expect(!search.canLoadMore)
        #expect(search.loadMoreError == nil)
    }

    @Test("a further page that comes back after another search has started is dropped")
    func overtakenPage() async throws {
        let gate = Gate()
        answerSearches { request in
            if request.query["pageToken"] != nil { gate.wait() }
            return Fixture.search(videos: [request.query["q"]! + (request.query["pageToken"] ?? "")], channels: [], next: "2")
        }
        search.search(term: "first")
        try await finished()
        async let page: Void = search.loadMore()
        try await until { asked("search").count == 2 }
        #expect(search.isLoadingMore)

        search.search(term: "second")
        #expect(!search.isLoadingMore)
        try await finished()
        gate.open()
        await page

        #expect(search.videos.map(\.id) == ["second"])
        #expect(search.canLoadMore)
        #expect(search.loadMoreError == nil)
    }

    @Test("a further page that fails leaves the results, and can be asked for again")
    func failedPage() async throws {
        answerSearches { request in
            request.query["pageToken"] == nil
                ? Fixture.search(videos: ["v1"], channels: [], next: "P2")
                : Fixture.error(status: 500, message: "Nope")
        }
        search.search(term: "nasa")
        try await finished()
        await search.loadMore()
        #expect(search.loadMoreError == "Nope")
        #expect(search.videos.map(\.id) == ["v1"])
        #expect(search.canLoadMore)

        answerSearches { _ in Fixture.search(videos: ["v2"], channels: [], next: nil) }
        await search.loadMore()
        #expect(search.loadMoreError == nil)
        #expect(search.videos.map(\.id) == ["v1", "v2"])
    }

    // MARK: What is shown

    @Test("channels come first when YouTube puts one first, and further pages only add below")
    func channelsFirst() async throws {
        answerSearches { request in
            let first = request.query["pageToken"] == nil
            // The fixture lists its videos first; YouTube puts the channel searched for there.
            return first
                ? Fixture.results([Fixture.found(channel: "UC1"), Fixture.found(video: "v1"), Fixture.found(channel: "UC2")], next: "P2")
                : Fixture.results([Fixture.found(channel: "UC3"), Fixture.found(video: "v2")], next: nil)
        }
        search.search(term: "nasa")
        try await finished()
        await search.loadMore()
        #expect(search.topChannels.map(\.id) == ["UC1", "UC2"])
        #expect(search.videos.map(\.id) == ["v1", "v2"])
        #expect(search.otherChannels.map(\.id) == ["UC3"])

        answerSearches { _ in Fixture.search(videos: ["v1"], channels: ["UC1"], next: nil) }
        search.search(term: "moon")
        try await finished()
        #expect(search.topChannels.isEmpty)
        #expect(search.otherChannels.map(\.id) == ["UC1"])
    }

    @Test("a page of results is given its avatars and subscriber counts, for one unit")
    func channelDetails() async throws {
        answerSearches { _ in Fixture.search(videos: ["v1"], channels: ["UC9"], next: nil) }
        stub.respond(to: "videos") { _ in Fixture.videos(["v1"]) }
        stub.respond(to: "channels") { _ in Fixture.channels(["UC1", "UC9"]) }

        search.search(term: "nasa")
        try await until { !search.avatars.isEmpty }

        #expect(asked("channels").map { Set(($0.query["id"] ?? "").split(separator: ",")) } == [["UC1", "UC9"]])
        #expect(search.avatars["UC1"]?.absoluteString == "https://yt3.ggpht.com/UC1")
        #expect(search.otherChannels.first?.subscriberCount == 1200)
        #expect(search.results.map(\.id) == ["video-v1", "channel-UC9"])
        #expect(stub.charges.map(\.endpoint) == ["search", "videos", "channels"])
        #expect(stub.charges.allSatisfy { $0.units == 1 })
    }

    @Test("titles are read as they were written, not as a web page would hold them")
    func escapedTitles() async throws {
        // The details that would replace them don't come.
        answerSearches { _ in
            Fixture.results([
                Fixture.found(video: "v1", title: "Tom &amp; Jerry &#39;&quot;&#x41; &lt;3", channelTitle: "R&amp;B"),
                Fixture.found(channel: "UC1", title: "AT&amp;T &amp;amp; co & more; R&D;")
            ], next: nil)
        }
        search.search(term: "tom")
        try await finished()
        #expect(search.videos.first?.title == "Tom & Jerry '\"A <3")
        #expect(search.videos.first?.channelTitle == "R&B")
        #expect(search.otherChannels.first?.title == "AT&T &amp; co & more; R&D;")
    }

    @Test("suggestions are the searches that match, then YouTube's, each once")
    func suggestions() {
        let list = SearchSuggestion.list(
            for: "lo",
            recents: ["Lo", "lofi", "slow jazz", "colours", "long drive", "nasa"],
            remote: ["LOFI", "long drive", "lo", "lofi beats", "lofi beats", "a", "b", "c", "d", "e"]
        )
        #expect(list.map(\.text) == ["lofi", "slow jazz", "colours", "long drive", "lofi beats", "a", "b", "c"])
        #expect(list.map(\.isRecent) == [true, true, true, false, false, false, false, false])
    }

    @Test("suggestions step aside for the results of a search, until its text is edited")
    func suggestionsAfterSearch() async throws {
        answerSearches { _ in Fixture.search(videos: ["v1"], channels: [], next: nil) }
        search.typed("nas")
        #expect(search.suggestions(for: "nas", recents: ["nasa"]).map(\.text) == ["nasa"])
        search.search(term: "nasa")
        #expect(search.suggestions(for: "nasa", recents: ["nasa live"]).isEmpty)
        search.typed("nasa")
        #expect(search.suggestions(for: "nasa", recents: ["nasa live"]).isEmpty)
        search.typed("nasa l")
        #expect(search.suggestions(for: "nasa l", recents: ["nasa live"]).map(\.text) == ["nasa live"])
        #expect(search.suggestions(for: "@nasa", recents: ["@nasa live"]).isEmpty)
    }

    @Test("YouTube is asked for suggestions once typing pauses, and never about a link",
          .enabled(if: SearchViewModel.suggestsFromYouTube && !DemoMode.isRunning))
    func remoteSuggestions() async throws {
        search.typed("n")
        search.typed("na ")
        try await until { !search.remoteSuggestions.isEmpty }
        #expect(search.suggestions(for: "na ", recents: ["Na One"]).map(\.text) == ["Na One", "na two"])
        search.typed("@nasa")
        #expect(search.remoteSuggestions.isEmpty)
    }

    // MARK: Links

    @Test("a link is opened, never searched for, wherever it comes from")
    func links() async throws {
        let id = "UCBR8-60-B28hp2BmDPdntcQ"
        stub.respond(to: "channels") { _ in Fixture.channels(["UC7"]) }

        search.search(term: "https://www.youtube.com/channel/\(id)")
        #expect(search.submissions == 1)
        try await opened()
        #expect(search.path == NavigationPath([channel(id)]))

        search.submitOrOpen(" @NASA\n")
        #expect(search.submissions == 2)
        #expect(search.isOpeningLink)
        try await opened()
        #expect(asked("channels").map(\.query["forHandle"]) == ["@NASA"])
        #expect(search.path.count == 2)
        #expect(asked("search").isEmpty)
        #expect(recents.terms.isEmpty)
    }

    @Test("a handle nobody has is said to be unknown")
    func unknownHandle() async throws {
        stub.respond(to: "channels") { _ in Fixture.channels([]) }
        search.submitOrOpen("@nobody")
        try await opened()
        #expect(search.linkError?.contains("@nobody") == true)
        #expect(search.path.isEmpty)
    }

    @Test("a link given up on while it is looked up opens nothing")
    func abandonedLink() async throws {
        let gate = Gate()
        stub.respond(to: "channels") { _ in
            gate.wait()
            return Fixture.channels(["UC7"])
        }
        answerSearches { _ in Fixture.search(videos: ["v1"], channels: [], next: nil) }

        search.submitOrOpen("@NASA")
        try await until { asked("channels").count == 1 }
        search.search(term: "moon")
        #expect(!search.isOpeningLink)
        try await finished()
        gate.open()
        try await Task.sleep(for: .milliseconds(100))

        #expect(search.path.isEmpty)
        #expect(search.linkError == nil)
        #expect(search.videos.map(\.id) == ["v1"])
    }

    @Test("a search closes the pages open over its results")
    func searchUnderAPage() async throws {
        answerSearches { _ in Fixture.search(videos: ["v1"], channels: [], next: nil) }
        search.path.append(channel("UC1"))
        search.search(term: "nasa")
        #expect(search.path.isEmpty)
        try await finished()
    }

    @Test("what is asked for over an open video comes out from under it")
    func searchUnderTheVideo() async throws {
        answerSearches { _ in Fixture.search(videos: ["v1"], channels: [], next: nil) }
        let player = PlayerManager.shared
        defer { player.isExpanded = false }

        player.isExpanded = true
        search.submitOrOpen("nasa")
        #expect(!player.isExpanded)
        try await finished()

        player.isExpanded = true
        search.submitOrOpen("https://www.youtube.com/channel/UCBR8-60-B28hp2BmDPdntcQ")
        try await opened()
        #expect(!player.isExpanded)
    }

    // MARK: Recent searches

    @Test("recent searches keep the last dozen, newest first, each once")
    func recentSearches() {
        for number in 1...14 { recents.record("search \(number)") }
        recents.record("  Search 10 ")
        recents.record("   ")
        #expect(recents.terms.count == 12)
        #expect(recents.terms.prefix(2) == ["Search 10", "search 14"])
        recents.remove("search 14")
        #expect(RecentSearchStore(defaults: scratch.defaults).terms == recents.terms)
        recents.clear()
        #expect(RecentSearchStore(defaults: scratch.defaults).terms.isEmpty)
    }

    // MARK: Helpers

    /// Answers every search with `responder`. Without a stub of their own, the calls that fill the
    /// results in fail, which the results must survive.
    private func answerSearches(_ responder: @escaping StubAPI.Responder) {
        stub.respond(to: "search", with: responder)
    }

    private func asked(_ endpoint: String) -> [StubRequest] {
        stub.requests.filter { $0.endpoint == endpoint }
    }

    private func channel(_ id: String) -> Channel {
        Channel(id: id, title: "", description: "", thumbnailURL: nil)
    }

    private func finished() async throws { try await until { !search.isSearching } }
    private func opened() async throws { try await until { !search.isOpeningLink } }

    /// Waits for the engine to get somewhere: it works in tasks of its own. A simulator running
    /// every test at once can take its time, so this only gives up when all is lost.
    private func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while !condition() {
            try #require(ContinuousClock.now < deadline, "nothing happened")
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// What a search says of the reader and of the text typed, and what comes back in return.
struct SearchTextTests {
    @Test("a plus sign that was typed is a plus sign for YouTube")
    func plusSigns() throws {
        var components = try #require(URLComponents(string: "https://example.com/search"))
        components.setQuery([
            URLQueryItem(name: "q", value: "canal+ c++ & co=50%"),
            URLQueryItem(name: "hl", value: "fr")
        ])
        #expect(components.percentEncodedQuery == "q=canal%2B%20c%2B%2B%20%26%20co%3D50%25&hl=fr")
        #expect(components.queryItems?.first?.value == "canal+ c++ & co=50%")
    }

    @Test("a search in a link reads as a web page writes one")
    func searchesInLinks() {
        func term(_ link: String) -> String? { URLComponents(string: link)?.formValue("q") }
        #expect(term("betteryoutube://search?q=lofi+beats") == "lofi beats")
        #expect(term("betteryoutube://search?q=lofi%20beats") == "lofi beats")
        #expect(term("betteryoutube://search?q=canal%2B&x=1") == "canal+")
        #expect(term("betteryoutube://search?x=1") == nil)
    }

    @Test("only a country is given as the reader's")
    func country() {
        #expect(Locale(identifier: "fr_FR").youTubeRegionCode == "FR")
        #expect(Locale(identifier: "es_419").youTubeRegionCode == nil)
        #expect(Locale(identifier: "en_001").youTubeRegionCode == nil)
    }

    @Test("one of Google's messages loses its markup")
    func markup() {
        #expect(HTMLText.plain("The <code><a href=\"/x#y\">videoId</a></code> parameter isn&#39;t valid.")
            == "The videoId parameter isn't valid.")
    }
}

/// The day's allowances, as they are counted here.
@MainActor
struct QuotaTrackerTests {
    private let scratch: ScratchDefaults
    private var defaults: UserDefaults { scratch.defaults }

    init() throws {
        scratch = try ScratchDefaults()
    }

    @Test("a search is counted on its own, and everything else in units")
    func twoAllowances() {
        let quota = QuotaTracker(defaults: defaults)
        #expect(quota.isUntouched)
        quota.record(units: QuotaTracker.cost(method: "GET"), endpoint: "search")
        quota.record(units: QuotaTracker.cost(method: "GET"), endpoint: "videos")
        quota.record(units: QuotaTracker.cost(method: "POST"), endpoint: "playlistItems")

        #expect(quota.searches == 1)
        #expect(quota.remainingSearches == 99)
        #expect(quota.used == 51)
        #expect(quota.remaining == 9_949)
        #expect(quota.breakdown.map(\.endpoint) == ["playlistItems", "videos"])

        let relaunched = QuotaTracker(defaults: defaults)
        #expect(relaunched.searches == 1)
        #expect(relaunched.used == 51)

        relaunched.reset()
        #expect(relaunched.isUntouched)
        #expect(QuotaTracker(defaults: defaults).isUntouched)
    }

    @Test("today's searches counted at the old price are counted again at the new one")
    func oldCount() {
        QuotaTracker(defaults: defaults).record(units: 7, endpoint: "videos")
        defaults.set(307, forKey: "quota_used")
        defaults.set(["videos": 7, "search": 300], forKey: "quota_spending")

        let quota = QuotaTracker(defaults: defaults)
        #expect(quota.searches == 3)
        #expect(quota.used == 7)
        #expect(QuotaTracker(defaults: defaults).searches == 3)
    }

    @Test("another day's count is not carried over")
    func anotherDay() {
        let quota = QuotaTracker(defaults: defaults)
        quota.record(units: 1, endpoint: "search")
        quota.record(units: 1, endpoint: "videos")
        defaults.set("2020-1-1", forKey: "quota_day")
        #expect(QuotaTracker(defaults: defaults).isUntouched)
    }

    @Test("the allowances come back within a day, at midnight in California")
    func resetDate() throws {
        let reset = QuotaTracker.resetDate
        #expect(reset > Date())
        #expect(reset < Date().addingTimeInterval(25 * 60 * 60))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        #expect(calendar.dateComponents([.hour, .minute, .second], from: reset) == DateComponents(hour: 0, minute: 0, second: 0))
    }
}

/// Defaults of a test's own, gone when it is over.
private final class ScratchDefaults {
    let defaults: UserDefaults
    private let name = "SearchTests.\(UUID().uuidString)"

    init() throws {
        defaults = try #require(UserDefaults(suiteName: name))
    }

    deinit {
        defaults.removePersistentDomain(forName: name)
    }
}
