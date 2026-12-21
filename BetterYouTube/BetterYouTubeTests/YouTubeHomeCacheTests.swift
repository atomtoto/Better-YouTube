import Foundation
import Testing
@testable import BetterYouTube

struct YouTubeHomeCacheTests {
    private func video(_ id: String) -> Video {
        Video(id: id, title: "Title " + id, channelId: "channel", channelTitle: "Channel",
              description: "Description", thumbnailURL: nil, publishedAt: nil,
              viewCount: 123, duration: "PT2M")
    }

    @Test("Home cache preserves YouTube ordering and display metadata, then clears")
    func roundTrip() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = YouTubeHomeCache(url: folder.appendingPathComponent("home.json"))
        let now = Date()
        let avatar = URL(string: "https://example.com/avatar.jpg")!
        cache.save(YouTubeHomeSnapshot(videos: [video("second"), video("first")],
                                      avatars: ["channel": avatar], savedAt: now))
        let restored = try #require(cache.load(now: now))
        #expect(restored.videos.map(\.id) == ["second", "first"])
        #expect(restored.videos.first?.title == "Title second")
        #expect(restored.videos.first?.viewCount == 123)
        #expect(restored.videos.first?.duration == "PT2M")
        #expect(restored.avatars["channel"] == avatar)
        #expect(cache.load(now: now.addingTimeInterval(86399)) != nil)
        #expect(cache.load(now: now.addingTimeInterval(86400)) == nil)
        #expect(cache.load(now: now.addingTimeInterval(-1)) == nil)
        cache.clear()
        #expect(cache.load(now: now) == nil)
    }

    @Test("Missing, empty and corrupt home caches are ignored")
    func invalidCache() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = YouTubeHomeCache(url: folder.appendingPathComponent("home.json"))
        #expect(cache.load() == nil)
        cache.save(YouTubeHomeSnapshot(videos: [], avatars: [:], savedAt: Date()))
        #expect(cache.load() == nil)
        try Data("broken JSON".utf8).write(to: cache.url)
        #expect(cache.load() == nil)
    }

    @Test("Home's own feeds open on what was saved, and a fresh one isn't bought again")
    @MainActor
    func savedFeedsAreReused() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = AccountLibraryCache(folder: folder)
        let now = Date()
        let signedIn = GoogleAuthService.shared.isSignedIn
        cache.save(HomeFeedSnapshot(recommended: [video("pick")], subscriptionVideos: [video("upload")],
                                    avatars: [:], signedIn: signedIn, savedAt: now.addingTimeInterval(-60)),
                   as: .homeFeeds)

        let stub = StubAPI()
        let home = HomeViewModel(service: stub.service, cache: cache, now: now)
        #expect(home.recommended.map(\.id) == ["pick"])
        #expect(home.subscriptionVideos.map(\.id) == ["upload"])

        let library = LibraryStore(fileURL: folder.appendingPathComponent("library.json"))
        await home.load(isSignedIn: signedIn, library: library)
        #expect(stub.requests.isEmpty)

        // A day on, the saved feed is too old to stand in for one.
        let later = HomeViewModel(service: stub.service, cache: cache, now: now.addingTimeInterval(24 * 60 * 60))
        #expect(later.recommended.isEmpty)
    }

    @Test("Home's feeds go on loading when the view that asked for them has asked again")
    @MainActor
    func loadOutlivesTheTask() async throws {
        let stub = StubAPI()
        let gate = Gate()
        stub.respond(to: "videos") { _ in
            gate.wait()
            return Fixture.videos(["v1", "v2"])
        }
        let home = HomeViewModel(service: stub.service, cache: nil)
        let library = LibraryStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))

        // Choosing another segment gives up on the task under way, and starts one more.
        let first = Task { await home.load(isSignedIn: false, library: library) }
        while stub.requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        first.cancel()
        async let second: Void = home.load(isSignedIn: false, library: library)
        gate.open()
        await second

        #expect(home.recommended.map(\.id) == ["v1", "v2"])
        #expect(!home.isLoading)
        #expect(home.errorMessage == nil)
        #expect(stub.requests.filter { $0.endpoint == "videos" }.count == 1)
    }

    @Test("a home feed left empty says why, until there is something to show")
    @MainActor
    func emptyFeedSaysWhy() async throws {
        let stub = StubAPI()
        stub.respond(to: "videos") { _ in Fixture.error(status: 500, message: "Nope") }
        let home = HomeViewModel(service: stub.service, cache: nil)
        let library = LibraryStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))

        await home.load(isSignedIn: false, library: library)
        #expect(home.recommended.isEmpty)
        #expect(home.errorMessage == "Nope")

        stub.respond(to: "videos") { _ in Fixture.videos(["v1"]) }
        await home.load(isSignedIn: false, library: library, force: true)
        #expect(home.recommended.map(\.id) == ["v1"])
        #expect(home.errorMessage == nil)

        // The feed on screen is better than a reason for not having another.
        stub.respond(to: "videos") { _ in Fixture.error(status: 500, message: "Nope") }
        await home.load(isSignedIn: false, library: library, force: true)
        #expect(home.recommended.map(\.id) == ["v1"])
        #expect(home.errorMessage == nil)
    }
}

struct ActiveChannelTests {
    private let google = Channel(id: "UCaaaaaaaaaaaaaaaaaaaaaa", title: "Mine", description: "",
                                 thumbnailURL: nil, handle: "@Mine")

    @Test("The channel id decides when youtube.com gives one")
    func comparesIDs() {
        #expect(!ActiveChannel(id: google.id, handle: "@other", name: nil).differs(from: google))
        #expect(ActiveChannel(id: "UCbbbbbbbbbbbbbbbbbbbbbb", handle: "@mine", name: nil).differs(from: google))
    }

    @Test("Without an id, handles are compared regardless of case and @")
    func comparesHandles() {
        #expect(!ActiveChannel(id: nil, handle: "mine", name: nil).differs(from: google))
        #expect(ActiveChannel(id: nil, handle: "@someone", name: "Mine").differs(from: google))
    }

    @Test("Nothing to compare is not a mismatch")
    func staysQuietWhenUnsure() {
        #expect(!ActiveChannel(id: nil, handle: nil, name: "Someone").differs(from: google))
        var noHandle = google
        noHandle.handle = nil
        #expect(!ActiveChannel(id: nil, handle: "@someone", name: nil).differs(from: noHandle))
    }
}
