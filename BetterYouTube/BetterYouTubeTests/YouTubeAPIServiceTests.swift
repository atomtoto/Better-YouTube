import Foundation
import Testing
@testable import BetterYouTube

/// The API client against canned responses: what it asks for, what it makes of the answers, what
/// it charges, and how it reports failure — all without a network, a key or a charge to the real
/// day's quota.
struct YouTubeAPIServiceTests {
    // MARK: Pagination

    @Test("a playlist page decodes, carries its next-page token and is filled in with durations")
    func playlistPage() async throws {
        let stub = StubAPI()
        stub.respond(to: "playlistItems") { request in
            #expect(request.query["playlistId"] == "PL1")
            #expect(request.query["pageToken"] == nil)
            return Fixture.playlistItems(["a1", "a2"], next: "PAGE2")
        }
        stub.respond(to: "videos") { request in
            #expect(request.query["id"] == "a1,a2")
            return Fixture.videos(["a1", "a2"])
        }

        let page = try await stub.service.videos(inPlaylist: "PL1", pageToken: nil)

        #expect(page.items.map(\.id) == ["a1", "a2"])
        #expect(page.nextPageToken == "PAGE2")
        #expect(page.items.first?.duration == "10:35")
        #expect(page.items.first?.viewCount == 1234)
    }

    @Test("the next page asks for the token it was handed")
    func nextPage() async throws {
        let stub = StubAPI()
        stub.respond(to: "playlistItems") { request in
            #expect(request.query["pageToken"] == "PAGE2")
            return Fixture.playlistItems(["b1"], next: nil)
        }
        stub.respond(to: "videos") { _ in Fixture.videos(["b1"]) }

        let page = try await stub.service.videos(inPlaylist: "PL1", pageToken: "PAGE2")

        #expect(page.items.map(\.id) == ["b1"])
        #expect(page.nextPageToken == nil)
    }

    @Test("a playlist is read as the account, which may be the only one allowed to; a channel's uploads aren't")
    func playlistUsesTheAccount() async throws {
        let stub = StubAPI(accessToken: "token")
        stub.respond(to: "playlistItems") { _ in Fixture.playlistItems(["a1"], next: nil) }
        stub.respond(to: "videos") { _ in Fixture.videos(["a1"]) }
        stub.respond(to: "channels") { _ in Fixture.channels(["UC1"], uploads: true) }

        _ = try await stub.service.videos(inPlaylist: "PL1", pageToken: nil)
        #expect(stub.requests.first { $0.endpoint == "playlistItems" }?.authorization == "Bearer token")

        _ = try await stub.service.videos(byChannel: "UC1", pageToken: nil)
        #expect(stub.requests.last { $0.endpoint == "playlistItems" }?.authorization == nil)
    }

    @Test("a video the details call doesn't return keeps what the playlist said")
    func enrichmentGap() async throws {
        let stub = StubAPI()
        stub.respond(to: "playlistItems") { _ in Fixture.playlistItems(["kept", "gone"], next: nil) }
        stub.respond(to: "videos") { _ in Fixture.videos(["kept"]) }

        let page = try await stub.service.videos(inPlaylist: "PL1", pageToken: nil)

        #expect(page.items.map(\.id) == ["kept", "gone"])
        #expect(page.items[0].duration == "10:35")
        #expect(page.items[1].duration == nil)
        #expect(page.items[1].title == "Video gone")
    }

    // MARK: Search

    @Test("search results are videos and channels, the videos given their durations")
    func searchResults() async throws {
        let stub = StubAPI()
        stub.respond(to: "search") { request in
            #expect(request.query["q"] == "pommes")
            #expect(request.query["type"] == "video,channel")
            return Fixture.search(videos: ["v1"], channels: ["UC1"], next: "S2")
        }
        stub.respond(to: "videos") { _ in Fixture.videos(["v1"]) }

        let page = try await stub.service.search(query: "pommes", pageToken: nil)

        #expect(page.items.count == 2)
        guard case .video(let video) = page.items[0], case .channel(let channel) = page.items[1] else {
            Issue.record("expected a video then a channel, got \(page.items)")
            return
        }
        #expect(video.id == "v1")
        #expect(video.duration == "10:35")
        #expect(channel.id == "UC1")
        #expect(page.nextPageToken == "S2")
    }

    @Test("length and date filters narrow the search to videos")
    func searchFilters() async throws {
        let stub = StubAPI()
        stub.respond(to: "search") { request in
            #expect(request.query["type"] == "video")
            #expect(request.query["videoDuration"] == "long")
            #expect(request.query["order"] == "date")
            #expect(request.query["publishedAfter"] != nil)
            return Fixture.search(videos: [], channels: [], next: nil)
        }

        var filters = SearchFilters()
        filters.duration = .long
        filters.order = .date
        filters.uploadDate = .week
        _ = try await stub.service.search(query: "x", filters: filters, pageToken: nil)
    }

    @Test("a search is made from the reader's country")
    func searchCountry() async throws {
        let stub = StubAPI()
        stub.respond(to: "search") { _ in Fixture.search(videos: [], channels: [], next: nil) }
        _ = try await stub.service.search(query: "x", pageToken: nil)
        #expect(stub.requests.first?.query["regionCode"] == Locale.current.youTubeRegionCode)
    }

    // MARK: Quota

    @Test("each call is charged at Google's price for its endpoint")
    func quotaCharges() async throws {
        let stub = StubAPI()
        stub.respond(to: "search") { _ in Fixture.search(videos: ["v1"], channels: [], next: nil) }
        stub.respond(to: "videos") { _ in Fixture.videos(["v1"]) }

        _ = try await stub.service.search(query: "x", pageToken: nil)

        #expect(stub.charges == [Charge(units: 1, endpoint: "search"), Charge(units: 1, endpoint: "videos")])
    }

    @Test("a refused call is charged too, as Google bills it")
    func refusedCallCharged() async throws {
        let stub = StubAPI()
        stub.respond(to: "videos") { _ in Fixture.error(status: 400, message: "Bad request") }

        await #expect(throws: APIError.self) {
            _ = try await stub.service.video(id: "x")
        }
        #expect(stub.charges == [Charge(units: 1, endpoint: "videos")])
    }

    // MARK: Failures

    @Test("with neither a key nor an account, nothing is sent")
    func missingCredentials() async throws {
        let stub = StubAPI(apiKey: "")

        do {
            _ = try await stub.service.video(id: "x")
            Issue.record("expected missing credentials")
        } catch APIError.missingCredentials {
            // Expected.
        }
        #expect(stub.requests.isEmpty)
        #expect(stub.charges.isEmpty)
    }

    @Test("an account-only call without an account says to sign in")
    func notSignedIn() async throws {
        let stub = StubAPI()

        do {
            _ = try await stub.service.myPlaylists()
            Issue.record("expected not signed in")
        } catch APIError.notSignedIn {
            // Expected.
        }
    }

    @Test("a sign-in that couldn't be renewed is not mistaken for no sign-in")
    func renewalFailed() async throws {
        let service = YouTubeAPIService(
            credentials: { .init(accessToken: nil, apiKey: "", renewalFailed: true) },
            recordSpend: { _, _ in }
        )
        do {
            _ = try await service.myPlaylists()
            Issue.record("expected the sign-in to be unreachable")
        } catch APIError.signInUnreachable {
            // Expected.
        }
        // A public call goes ahead on the key alone.
        let stub = StubAPI(renewalFailed: true)
        stub.respond(to: "videos") { _ in Fixture.videos(["x"]) }
        _ = try await stub.service.video(id: "x")
        #expect(stub.requests.count == 1)
    }

    @Test("Google's token errors read as a sentence, not as JSON")
    func tokenFailureMessage() {
        let body = Data(#"{"error": "invalid_grant", "error_description": "Bad Request"}"#.utf8)
        let message = GoogleAuthService.tokenFailureMessage(body, status: 400)
        #expect(message.contains("Bad Request"))
        #expect(message.contains("invalid_grant"))
        #expect(!message.contains("{"))
        #expect(!GoogleAuthService.tokenFailureMessage(Data("<html>".utf8), status: 503).contains("<html>"))
    }

    @Test("a 404 is told apart from other failures")
    func notFound() async throws {
        let stub = StubAPI()
        stub.respond(to: "playlists") { _ in Fixture.error(status: 404, message: "Playlist not found") }

        do {
            _ = try await stub.service.playlist(id: "gone")
            Issue.record("expected not found")
        } catch APIError.notFound {
            // Expected.
        }
    }

    @Test("Google's own message is what an error says")
    func serverMessage() async throws {
        let stub = StubAPI()
        stub.respond(to: "videos") { _ in Fixture.error(status: 403, message: "The request cannot be completed because you have exceeded your quota.", reason: "quotaExceeded") }

        do {
            _ = try await stub.service.video(id: "x")
            Issue.record("expected a server error")
        } catch APIError.server(let message) {
            #expect(message.contains("quota"))
        }
    }

    @Test("a day's allowance used up says so, and when it comes back, under any of Google's refusals")
    func quotaUsedUp() async throws {
        let refusals: [(status: Int, reason: String, message: String)] = [
            (403, "quotaExceeded", "The request cannot be completed because you have exceeded your <a href=\"/youtube/v3/getting-started#quota\">quota</a>."),
            (429, "rateLimitExceeded", "Quota exceeded for quota metric 'Search Queries' and limit 'Search Queries per day' of service 'youtube.googleapis.com'.")
        ]
        let reset = QuotaTracker.resetDate.formatted(date: .omitted, time: .shortened)
        for refusal in refusals {
            let stub = StubAPI()
            stub.respond(to: "search") { _ in Fixture.error(status: refusal.status, message: refusal.message, reason: refusal.reason) }
            stub.respond(to: "channels") { _ in Fixture.error(status: refusal.status, message: refusal.message, reason: refusal.reason) }

            let search = await message { _ = try await stub.service.search(query: "x", pageToken: nil) }
            #expect(search?.contains("searches") == true, "\(refusal)")
            #expect(search?.contains(reset) == true, "\(refusal)")
            let other = await message { _ = try await stub.service.channel(id: "UC1") }
            #expect(other?.contains("quota") == true, "\(refusal)")
            #expect(other?.contains("searches") == false, "\(refusal)")
        }
    }

    @Test("asking too fast is not taken for a day's allowance used up")
    func tooManyRequests() async throws {
        let stub = StubAPI()
        stub.respond(to: "search") { _ in Fixture.error(status: 429, message: "Quota exceeded for quota metric 'Search Queries' and limit 'Search Queries per minute'.", reason: "rateLimitExceeded") }
        let refusal = await message { _ = try await stub.service.search(query: "x", pageToken: nil) }
        #expect(refusal?.contains("minute") == true)
        #expect(refusal?.contains("used up") == false)
    }

    @Test("comments turned off are said to be, without Google's markup")
    func commentsTurnedOff() async throws {
        let stub = StubAPI()
        stub.respond(to: "commentThreads") { _ in Fixture.error(status: 403, message: "The video identified by the <code>videoId</code> parameter has disabled comments.", reason: "commentsDisabled") }
        let refusal = await message { _ = try await stub.service.comments(videoId: "x") }
        #expect(refusal == "Comments are turned off.")
    }

    /// What a call that fails has to say.
    private func message(_ call: () async throws -> Void) async -> String? {
        do {
            try await call()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    @Test("an unreadable answer is a decoding error, not a crash")
    func decodingError() async throws {
        let stub = StubAPI()
        stub.respond(to: "videos") { _ in (200, Data("not json".utf8)) }

        do {
            _ = try await stub.service.video(id: "x")
            Issue.record("expected a decoding error")
        } catch APIError.decoding {
            // Expected.
        }
    }

    @Test("the key goes in the query, and no account token with it")
    func keyInQuery() async throws {
        let stub = StubAPI()
        stub.respond(to: "videos") { request in
            #expect(request.query["key"] == stub.apiKey)
            #expect(request.authorization == nil)
            return Fixture.videos(["x"])
        }
        _ = try await stub.service.video(id: "x")
    }

    @Test("comments carry the account when there is one, and are read with the key when not")
    func commentsUseTheAccountIfThere() async throws {
        let signedIn = StubAPI(accessToken: "token")
        signedIn.respond(to: "commentThreads") { request in
            #expect(request.authorization == "Bearer token")
            return Fixture.json(["items": []])
        }
        _ = try await signedIn.service.comments(videoId: "x", order: .relevance, pageToken: nil)

        // Signed in, with Google out of reach for the token's renewal: the key still reads them.
        let unrenewed = StubAPI(renewalFailed: true)
        let key = unrenewed.apiKey
        unrenewed.respond(to: "commentThreads") { request in
            #expect(request.authorization == nil)
            #expect(request.query["key"] == key)
            return Fixture.json(["items": []])
        }
        _ = try await unrenewed.service.comments(videoId: "x", order: .relevance, pageToken: nil)
        #expect(unrenewed.requests.count == 1)
    }

    // MARK: A channel's page

    @Test("a channel whose videos don't come says why, keeps its header, and can be asked for again")
    @MainActor
    func channelVideosFail() async throws {
        let stub = StubAPI()
        stub.respond(to: "channels") { _ in Fixture.channels(["UC1"], uploads: true) }
        stub.respond(to: "playlistItems") { _ in Fixture.error(status: 500, message: "Nope") }
        let viewModel = ChannelViewModel(channelId: "UC1", service: stub.service)

        await viewModel.load()
        #expect(viewModel.channel?.title == "Channel UC1")
        #expect(viewModel.errorMessage == "Nope")
        #expect(!viewModel.hasLoaded)

        stub.respond(to: "playlistItems") { _ in Fixture.playlistItems(["a1"], next: nil) }
        await viewModel.load()
        #expect(viewModel.videos.map(\.id) == ["a1"])
        #expect(viewModel.errorMessage == nil)
        #expect(viewModel.hasLoaded)
    }

    @Test("a channel that has never uploaded anything has no videos, and nothing wrong with it")
    @MainActor
    func channelWithoutUploads() async throws {
        let stub = StubAPI()
        stub.respond(to: "channels") { _ in Fixture.channels(["UC1"], uploads: true) }
        stub.respond(to: "playlistItems") { _ in Fixture.error(status: 404, message: "The playlist identified with the request's playlistId parameter cannot be found.", reason: "playlistNotFound") }
        let viewModel = ChannelViewModel(channelId: "UC1", service: stub.service)

        await viewModel.load()
        #expect(viewModel.hasLoaded)
        #expect(viewModel.videos.isEmpty)
        #expect(viewModel.errorMessage == nil)
    }

    @Test("a channel nobody has is said not to exist")
    @MainActor
    func unknownChannel() async throws {
        let stub = StubAPI()
        stub.respond(to: "channels") { _ in Fixture.channels([]) }
        let viewModel = ChannelViewModel(channelId: "UC0", service: stub.service)

        await viewModel.load()
        #expect(viewModel.channel == nil)
        #expect(!viewModel.hasLoaded)
        #expect(viewModel.errorMessage == APIError.notFound.localizedDescription)
    }

    @Test("a channel left while it loads has nothing to say, and loads when it is come back to")
    @MainActor
    func channelLeftEarly() async throws {
        let stub = StubAPI()
        let gate = Gate()
        stub.respond(to: "channels") { _ in
            gate.wait()
            return Fixture.channels(["UC1"], uploads: true)
        }
        stub.respond(to: "playlistItems") { _ in Fixture.playlistItems(["a1"], next: nil) }
        let viewModel = ChannelViewModel(channelId: "UC1", service: stub.service)

        let visit = Task { await viewModel.load() }
        while stub.requests.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        visit.cancel()
        await visit.value
        #expect(viewModel.errorMessage == nil)
        #expect(!viewModel.hasLoaded)
        #expect(!viewModel.isLoading)

        gate.open()
        gate.open()
        stub.respond(to: "channels") { _ in Fixture.channels(["UC1"], uploads: true) }
        await viewModel.load()
        #expect(viewModel.videos.map(\.id) == ["a1"])
    }

    @Test("a channel's playlists page through with their counts")
    @MainActor
    func channelPlaylists() async throws {
        let stub = StubAPI()
        stub.respond(to: "playlists") { request in
            #expect(request.query["channelId"] == "UC1")
            if request.query["pageToken"] == "P2" {
                return Fixture.playlists(["PL3"], next: nil)
            }
            return Fixture.playlists(["PL1", "PL2"], next: "P2")
        }

        let viewModel = ChannelViewModel(channelId: "UC1", service: stub.service)
        await viewModel.loadPlaylists()
        #expect(viewModel.playlists.map(\.id) == ["PL1", "PL2"])
        #expect(viewModel.canLoadMorePlaylists)
        #expect(viewModel.playlists.first?.itemCount == 12)

        await viewModel.loadPlaylists()
        #expect(viewModel.playlists.map(\.id) == ["PL1", "PL2", "PL3"])
        #expect(!viewModel.canLoadMorePlaylists)

        // Nothing left to ask for.
        await viewModel.loadPlaylists()
        #expect(stub.requests.count == 2)
    }

    // MARK: The player's details

    @Test("details already read are shown again as they are when the player reopens")
    @MainActor
    func playerDetailsAreReused() async throws {
        let stub = StubAPI()
        stub.respond(to: "videos") { _ in Fixture.videos(["x"]) }
        stub.respond(to: "commentThreads") { _ in Fixture.json(["items": []]) }
        stub.respond(to: "channels") { _ in Fixture.json(["items": []]) }
        let video = Video(id: "x", title: "Video x", channelId: "UC1", channelTitle: "Channel",
                          description: "", thumbnailURL: nil, publishedAt: nil)

        let details = VideoDetailViewModel(video: video, service: stub.service)
        await details.loadAll()
        let firstRead = stub.requests.count
        #expect(firstRead > 0)
        await details.loadAll()
        #expect(stub.requests.count == firstRead)

        #expect(VideoDetailViewModel.forVideo(video) === VideoDetailViewModel.forVideo(video))
        let other = Video(id: "y", title: "Video y", channelId: "UC1", channelTitle: "Channel",
                          description: "", thumbnailURL: nil, publishedAt: nil)
        #expect(VideoDetailViewModel.forVideo(other).video.id == "y")
    }

    @Test("details that failed once are read again, and then only once")
    @MainActor
    func playerDetailsAfterAFailure() async throws {
        let stub = StubAPI()
        stub.respond(to: "videos") { _ in Fixture.error(status: 500, message: "Nope") }
        stub.respond(to: "commentThreads") { _ in Fixture.json(["items": []]) }
        stub.respond(to: "channels") { _ in Fixture.channels(["UC1"]) }
        let details = VideoDetailViewModel(
            video: Video(id: "x", title: "Video x", channelId: "UC1", channelTitle: "Channel",
                         description: "", thumbnailURL: nil, publishedAt: nil),
            service: stub.service
        )
        await details.loadAll()
        #expect(details.errorMessage == "Nope")

        stub.respond(to: "videos") { _ in Fixture.videos(["x"]) }
        await details.loadAll()
        #expect(details.errorMessage == nil)
        #expect(details.video.viewCount == 1234)

        let read = stub.requests.count
        await details.loadAll()
        #expect(stub.requests.count == read)
    }

    // MARK: YouTube's suggestions

    @Test("YouTube's suggestion list is read from the second element")
    func suggestions() {
        let data = Data(#"["pomme de",["pomme de terre au four","pomme de reinette"],[],{"google:suggestsubtypes":[[512]]}]"#.utf8)
        #expect(YouTubeSuggestions.parse(data) == ["pomme de terre au four", "pomme de reinette"])
        #expect(YouTubeSuggestions.parse(Data("[]".utf8)).isEmpty)
        #expect(YouTubeSuggestions.parse(Data("oops".utf8)).isEmpty)
    }
}

// MARK: - The stub

/// One charge the client recorded.
struct Charge: Equatable, Sendable {
    let units: Int
    let endpoint: String
}

/// A request as the stub saw it.
struct StubRequest: Sendable {
    let endpoint: String
    let query: [String: String]
    let authorization: String?
}

/// A `YouTubeAPIService` whose network is a table of canned answers. Each stub has a key of its
/// own, which is how the shared URL protocol tells the tests' requests apart when they run side
/// by side.
final class StubAPI: @unchecked Sendable {
    typealias Responder = @Sendable (StubRequest) -> (Int, Data)

    let apiKey: String
    let service: YouTubeAPIService
    private let lock = NSLock()
    private var responders: [String: Responder] = [:]
    private var recordedRequests: [StubRequest] = []
    private var recordedCharges: [Charge] = []

    init(apiKey: String = "test-\(UUID().uuidString)", accessToken: String? = nil, renewalFailed: Bool = false) {
        self.apiKey = apiKey
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let routeKey = apiKey
        let box = WeakBox()
        service = YouTubeAPIService(
            session: URLSession(configuration: configuration),
            credentials: { .init(accessToken: accessToken, apiKey: routeKey, renewalFailed: renewalFailed) },
            recordSpend: { units, endpoint in box.stub?.record(Charge(units: units, endpoint: endpoint)) }
        )
        box.stub = self
        StubURLProtocol.register(self, for: apiKey)
    }

    deinit {
        StubURLProtocol.unregister(apiKey)
    }

    var requests: [StubRequest] { lock.withLock { recordedRequests } }
    var charges: [Charge] { lock.withLock { recordedCharges } }

    func respond(to endpoint: String, with responder: @escaping Responder) {
        lock.withLock { responders[endpoint] = responder }
    }

    fileprivate func answer(_ request: StubRequest) -> (Int, Data) {
        let responder = lock.withLock {
            recordedRequests.append(request)
            return responders[request.endpoint]
        }
        return responder?(request) ?? Fixture.error(status: 500, message: "No stub for \(request.endpoint)")
    }

    private func record(_ charge: Charge) {
        lock.withLock { recordedCharges.append(charge) }
    }

    private final class WeakBox: @unchecked Sendable {
        weak var stub: StubAPI?
    }
}

final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var stubs: [String: WeakStub] = [:]

    private struct WeakStub {
        weak var stub: StubAPI?
    }

    static func register(_ stub: StubAPI, for key: String) {
        lock.withLock { stubs[key] = WeakStub(stub: stub) }
    }

    static func unregister(_ key: String) {
        _ = lock.withLock { stubs.removeValue(forKey: key) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] { query[item.name] = item.value }
        let stub = Self.lock.withLock { query["key"].flatMap { Self.stubs[$0]?.stub } }
        guard let stub else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let asked = StubRequest(
            endpoint: url.lastPathComponent,
            query: query,
            authorization: request.value(forHTTPHeaderField: "Authorization")
        )
        // Off the loading thread, where an answer a test holds back would hold back the others.
        DispatchQueue.global().async {
            let (status, data) = stub.answer(asked)
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            self.answering.withLock {
                guard !self.isStopped else { return }
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: data)
                self.client?.urlProtocolDidFinishLoading(self)
            }
        }
    }

    /// A request given up on mustn't be answered any more, and that is said from another thread.
    override func stopLoading() { answering.withLock { isStopped = true } }

    private let answering = NSRecursiveLock()
    private var isStopped = false
}

/// An answer held back until the test lets it go.
final class Gate: Sendable {
    private let semaphore = DispatchSemaphore(value: 0)

    func wait() { semaphore.wait() }
    func open() { semaphore.signal() }
}

// MARK: - Canned answers, in the API's own shapes

enum Fixture {
    static func json(_ object: Any) -> (Int, Data) {
        (200, try! JSONSerialization.data(withJSONObject: object))
    }

    static func error(status: Int, message: String, reason: String? = nil) -> (Int, Data) {
        var error: [String: Any] = ["code": status, "message": message]
        if let reason { error["errors"] = [["reason": reason, "message": message]] }
        return (status, try! JSONSerialization.data(withJSONObject: ["error": error]))
    }

    private static func page(_ items: [Any], next: String?) -> (Int, Data) {
        var body: [String: Any] = ["items": items]
        if let next { body["nextPageToken"] = next }
        return json(body)
    }

    static func playlistItems(_ ids: [String], next: String?) -> (Int, Data) {
        page(ids.map { id in
            [
                "id": "item-\(id)",
                "snippet": [
                    "title": "Video \(id)",
                    "publishedAt": "2025-03-01T12:00:00Z",
                    "videoOwnerChannelId": "UC1",
                    "videoOwnerChannelTitle": "Channel",
                    "thumbnails": ["high": ["url": "https://i.ytimg.com/vi/\(id)/hqdefault.jpg"]],
                    "resourceId": ["kind": "youtube#video", "videoId": id],
                ],
                "contentDetails": ["videoId": id],
            ]
        }, next: next)
    }

    static func videos(_ ids: [String]) -> (Int, Data) {
        page(ids.map { id in
            [
                "id": id,
                "snippet": [
                    "title": "Video \(id)",
                    "channelId": "UC1",
                    "channelTitle": "Channel",
                    "publishedAt": "2025-03-01T12:00:00Z",
                    "thumbnails": ["maxres": ["url": "https://i.ytimg.com/vi/\(id)/maxresdefault.jpg"]],
                ],
                "statistics": ["viewCount": "1234", "likeCount": "56"],
                "contentDetails": ["duration": "PT10M35S"],
            ]
        }, next: nil)
    }

    static func search(videos: [String], channels: [String], next: String?) -> (Int, Data) {
        results(videos.map { found(video: $0) } + channels.map { found(channel: $0) }, next: next)
    }

    /// A page of search results in an order of the test's own, made of `found(…)`.
    static func results(_ items: [[String: Any]], next: String?) -> (Int, Data) {
        page(items, next: next)
    }

    static func found(video id: String, title: String? = nil, channelTitle: String = "Channel") -> [String: Any] {
        ["id": ["kind": "youtube#video", "videoId": id],
         "snippet": ["title": title ?? "Video \(id)", "channelId": "UC1", "channelTitle": channelTitle]]
    }

    static func found(channel id: String, title: String? = nil) -> [String: Any] {
        ["id": ["kind": "youtube#channel", "channelId": id], "snippet": ["title": title ?? "Channel \(id)"]]
    }

    /// `uploads` names each channel's uploads playlist too, which only some calls ask for.
    static func channels(_ ids: [String], uploads: Bool = false) -> (Int, Data) {
        page(ids.map { id in
            var channel: [String: Any] = [
                "id": id,
                "snippet": ["title": "Channel \(id)", "thumbnails": ["high": ["url": "https://yt3.ggpht.com/\(id)"]]],
                "statistics": ["subscriberCount": "1200", "videoCount": "34"],
            ]
            if uploads { channel["contentDetails"] = ["relatedPlaylists": ["uploads": "UU-\(id)"]] }
            return channel
        }, next: nil)
    }

    static func playlists(_ ids: [String], next: String?) -> (Int, Data) {
        page(ids.map { id in
            [
                "id": id,
                "snippet": ["title": "Playlist \(id)", "channelTitle": "Channel"],
                "contentDetails": ["itemCount": 12],
            ]
        }, next: next)
    }
}

/// The dates and view counts a playlist read from the website doesn't carry — what the orders by
/// date and by views are made of. Without them those orders left the list exactly as it was.
@MainActor
struct PlaylistDetailsTests {
    @Test("A page that knows only titles and thumbnails is filled in where the API can say more")
    func fillsInWhatThePageLeavesOut() async throws {
        let stub = StubAPI()
        stub.respond(to: "playlistItems") { _ in Fixture.playlistItems(["a1", "a2"], next: nil) }
        let viewModel = PlaylistViewModel(playlist: playlist, service: stub.service)

        // The details aren't asked for on the way in: a playlist opened to be played costs what it
        // always did. Without them the list has a date but no view count.
        await viewModel.load()
        #expect(viewModel.videos.map(\.id) == ["a1", "a2"])
        #expect(viewModel.videos.first?.publishedAt != nil)
        #expect(viewModel.videos.first?.viewCount == nil)

        stub.respond(to: "videos") { request in
            #expect(request.query["id"] == "a1,a2")
            return Fixture.videos(["a1", "a2"])
        }
        await viewModel.fillInDetails()

        // The playlist's own order survives the filling in, and the row gains its length.
        #expect(viewModel.videos.map(\.id) == ["a1", "a2"])
        #expect(viewModel.videos.first?.viewCount == 1234)
        #expect(viewModel.videos.first?.duration == "10:35")
    }

    @Test("A list that already knows both is not asked about again")
    func leavesAFullListAlone() async throws {
        let stub = StubAPI()
        stub.respond(to: "playlistItems") { _ in Fixture.playlistItems(["a1"], next: nil) }
        stub.respond(to: "videos") { _ in Fixture.videos(["a1"]) }
        let viewModel = PlaylistViewModel(playlist: playlist, service: stub.service)
        await viewModel.load()

        let asked = stub.requests.count
        await viewModel.fillInDetails()
        #expect(stub.requests.count == asked)
    }

    @Test("A video the details call doesn't know keeps what the page said")
    func keepsWhatItHas() async throws {
        let stub = StubAPI()
        stub.respond(to: "playlistItems") { _ in Fixture.playlistItems(["kept", "gone"], next: nil) }
        let viewModel = PlaylistViewModel(playlist: playlist, service: stub.service)
        await viewModel.load()

        stub.respond(to: "videos") { _ in Fixture.videos(["kept"]) }
        await viewModel.fillInDetails()

        #expect(viewModel.videos.map(\.id) == ["kept", "gone"])
        #expect(viewModel.videos[0].viewCount == 1234)
        #expect(viewModel.videos[1].viewCount == nil)
        #expect(viewModel.videos[1].title == "Video gone")
    }

    @Test("A playlist that doesn't come says why, asked for once, and can be asked for again")
    func failsAndTriesAgain() async throws {
        let stub = StubAPI()
        stub.respond(to: "playlistItems") { _ in Fixture.error(status: 500, message: "Nope") }
        let viewModel = PlaylistViewModel(playlist: playlist, service: stub.service)
        await viewModel.load()
        #expect(viewModel.errorMessage == "Nope")
        #expect(!viewModel.hasLoaded)
        #expect(stub.requests.count == 1)

        stub.respond(to: "playlistItems") { _ in Fixture.playlistItems([], next: nil) }
        await viewModel.load()
        #expect(viewModel.errorMessage == nil)
        #expect(viewModel.hasLoaded)
        #expect(viewModel.videos.isEmpty)
    }

    @Test("A playlist left while it loads is there when it is come back to")
    func outlivesTheVisit() async throws {
        let stub = StubAPI()
        let gate = Gate()
        stub.respond(to: "playlistItems") { _ in
            gate.wait()
            return Fixture.playlistItems(["a1"], next: nil)
        }
        let viewModel = PlaylistViewModel(playlist: playlist, service: stub.service)
        let visit = Task { await viewModel.load() }
        while stub.requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        visit.cancel()
        let nextVisit = Task { await viewModel.load() }
        try await Task.sleep(for: .milliseconds(50))
        gate.open()
        await visit.value
        await nextVisit.value

        #expect(viewModel.videos.map(\.id) == ["a1"])
        #expect(viewModel.errorMessage == nil)
        #expect(viewModel.hasLoaded && !viewModel.isLoading)
        #expect(stub.requests.filter { $0.endpoint == "playlistItems" }.count == 1)
    }

    @Test("A video the playlist holds twice is listed once, on one page or over two")
    func listsEachVideoOnce() async throws {
        let stub = StubAPI()
        stub.respond(to: "playlistItems") { request in
            request.query["pageToken"] == nil
                ? Fixture.playlistItems(["a1", "a2", "a1"], next: "P2")
                : Fixture.playlistItems(["a2", "a3", "a3"], next: nil)
        }
        let viewModel = PlaylistViewModel(playlist: playlist, service: stub.service)
        await viewModel.load()
        #expect(viewModel.videos.map(\.id) == ["a1", "a2"])
        await viewModel.loadMore()
        #expect(viewModel.videos.map(\.id) == ["a1", "a2", "a3"])
        #expect(!viewModel.canLoadMore)
    }

    private var playlist: Playlist {
        Playlist(id: "PL1", title: "List", description: "", thumbnailURL: nil, itemCount: 2)
    }
}

/// Renewing the Google sign-in, against a keychain and a Google of the test's own.
@MainActor
struct GoogleRenewalTests {
    @MainActor
    private final class Google {
        var stored: OAuthTokens?
        var requests = 0
        /// Held until the test lets Google answer.
        var answer: CheckedContinuation<OAuthTokens, Error>?

        init() {
            stored = OAuthTokens(accessToken: "old", refreshToken: "refresh", expiresAt: .distantPast, grantedScope: nil)
        }

        func service() -> GoogleAuthService {
            GoogleAuthService(
                storage: SignInStorage(load: { self.stored }, save: { self.stored = $0; return true },
                                       clear: { self.stored = nil }),
                refresher: { _ in
                    self.requests += 1
                    return try await withCheckedThrowingContinuation { self.answer = $0 }
                }
            )
        }

        func waitForRequest() async throws {
            let deadline = Date().addingTimeInterval(3)
            while answer == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
            try #require(answer != nil)
        }
    }

    private let renewed = OAuthTokens(accessToken: "new", refreshToken: nil,
                                      expiresAt: Date().addingTimeInterval(3600), grantedScope: nil)

    @Test("requests made together share one renewal")
    func sharedRenewal() async throws {
        let google = Google()
        let service = google.service()
        async let first = service.accessToken()
        async let second = service.accessToken()
        try await google.waitForRequest()
        for _ in 0..<10 { await Task.yield() }
        google.answer?.resume(returning: renewed)
        #expect(await [first, second] == ["new", "new"])
        #expect(google.requests == 1)
        #expect(google.stored?.accessToken == "new")
        #expect(google.stored?.refreshToken == "refresh")
    }

    @Test("signing out while a renewal is under way stays signed out", arguments: [false, true])
    func signOutDuringRenewal(isRefused: Bool) async throws {
        let google = Google()
        let service = google.service()
        async let token = service.accessToken()
        try await google.waitForRequest()
        service.signOut()
        if isRefused {
            google.answer?.resume(throwing: AuthError.tokenRejected("revoked"))
        } else {
            google.answer?.resume(returning: renewed)
        }
        #expect(await token == nil)
        #expect(google.stored == nil)
        #expect(!service.hasRealSignIn)
        // Signing out on purpose is not something to explain.
        #expect(service.lastSignOutReason == nil)
    }
}
