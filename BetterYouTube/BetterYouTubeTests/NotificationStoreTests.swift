import Foundation
import Testing
@testable import BetterYouTube

@MainActor
struct NotificationStoreTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeStore() -> NotificationStore {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("notifications-\(UUID().uuidString).json")
        let store = NotificationStore(fileURL: url)
        store.mode = .all
        return store
    }

    private func video(_ id: String, channel: String = "UC1", age: TimeInterval = 60 * 60 * 24 * 30) -> Video {
        Video(id: id, title: id, channelId: channel, channelTitle: channel, description: "",
              thumbnailURL: nil, publishedAt: now.addingTimeInterval(-age))
    }

    @Test("the first check only records what exists")
    func bootstrapAnnouncesNothing() {
        let store = makeStore()
        #expect(store.ingest([video("a"), video("b")], now: now).isEmpty)
        #expect(store.ingest([video("a"), video("c")], now: now).map(\.id) == ["c"])
    }

    @Test("a video still in a channel's latest uploads is never announced twice")
    func ledgerKeepsRecentlySeenVideos() {
        let store = makeStore()
        _ = store.ingest([video("keep")], now: now)
        // Fill the ledger past its cap, seeing the long-lived video again along the way, the
        // way every check of a quiet channel does.
        for batch in 0..<25 {
            let flood = (0..<100).map { video("v\(batch)-\($0)") }
            _ = store.ingest(flood + [video("keep")], now: now)
        }
        #expect(store.ingest([video("keep")], now: now).isEmpty)
    }

    @Test("a channel read for the first time announces only what it just uploaded")
    func newChannelAnnouncesOnlyFreshUploads() {
        let store = makeStore()
        _ = store.ingest([video("old", channel: "UC1")], now: now)

        let backCatalogue = video("archive", channel: "UC2", age: 60 * 60 * 24 * 10)
        let justUploaded = video("fresh", channel: "UC2", age: 60 * 60)
        let announced = store.ingest([backCatalogue, justUploaded], now: now)
        #expect(announced.map(\.id) == ["fresh"])

        // From then on the channel is known, and anything new from it is news.
        let next = video("later", channel: "UC2", age: 60 * 60 * 24 * 3)
        #expect(store.ingest([next], now: now).map(\.id) == ["later"])
    }

    @Test("selected channels are checked, not the start of the alphabet")
    func checksTheChannelsNotificationsAreOnFor() {
        let store = makeStore()
        store.mode = .selected
        store.toggleOptIn("UCzebra")
        store.toggleOptIn("UCapple")
        #expect(store.channelsToCheck(subscriptions: ["UCa", "UCb"]) == ["UCapple", "UCzebra"])

        store.mode = .all
        #expect(store.channelsToCheck(subscriptions: ["UCa", "UCzebra", "UCb"])
            == ["UCapple", "UCzebra", "UCa", "UCb"])

        store.mode = .off
        #expect(store.channelsToCheck(subscriptions: ["UCa"]).isEmpty)
    }

    @Test("with more channels than one check reads, the bells are always read and the others take turns")
    func channelsTakeTurns() {
        let store = makeStore()
        store.toggleOptIn("UCbell")
        let subscriptions = (1...5).map { "UC\($0)" } + ["UCbell"]
        func check() -> [String] {
            let channels = store.channelsToCheck(subscriptions: subscriptions, limit: 3)
            store.recordChannelsChecked(channels)
            return channels
        }
        #expect(check() == ["UCbell", "UC1", "UC2"])
        #expect(check() == ["UCbell", "UC3", "UC4"])
        #expect(check() == ["UCbell", "UC5", "UC1"])

        // More bells than a check reads: they take turns as well.
        store.mode = .selected
        for channel in ["UCa", "UCb", "UCc"] { store.toggleOptIn(channel) }
        #expect(Set(check() + check()) == ["UCa", "UCb", "UCbell", "UCc"])
    }

    @Test("a notification removed from the inbox is not imported from YouTube again")
    func removedNotificationsStayRemoved() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("notifications-\(UUID().uuidString).json")
        let store = NotificationStore(fileURL: url)
        #expect(store.absorbYouTubeNotifications([video("a"), video("b"), video("c")], now: now).count == 3)

        store.remove(at: IndexSet(integer: store.items.firstIndex { $0.id == "b" }!))
        #expect(store.absorbYouTubeNotifications([video("a"), video("b"), video("c")], now: now).count == 0)
        #expect(Set(store.items.map(\.id)) == ["a", "c"])

        store.clear()
        let relaunched = NotificationStore(fileURL: url)
        #expect(relaunched.absorbYouTubeNotifications([video("a"), video("b"), video("c"), video("d")], now: now).count == 1)
        #expect(relaunched.items.map(\.id) == ["d"])
    }

    @Test("an upload YouTube's inbox names first is announced once, and older ones only filed")
    func importAnnouncesFreshUploads() {
        let store = makeStore()
        // The first import only records what is there, however recent.
        let first = store.absorbYouTubeNotifications([video("first", age: 60)], now: now)
        #expect(first.count == 1)
        #expect(first.announced.isEmpty)
        #expect(store.unreadCount == 0)

        let fresh = video("fresh", age: 60 * 60)
        let old = video("old", age: 60 * 60 * 24 * 3)
        let second = store.absorbYouTubeNotifications([fresh, old], now: now)
        #expect(second.count == 2)
        #expect(second.announced.map(\.id) == ["fresh"])
        #expect(store.items.filter { !$0.isRead }.map(\.id) == ["fresh"])

        // Neither the next import nor the check of the channel says it again.
        #expect(store.absorbYouTubeNotifications([fresh, old], now: now).announced.isEmpty)
        #expect(store.ingest([fresh, old], now: now).isEmpty)
    }

    @Test("a bell turned off here stays off, however often YouTube's inbox names the channel")
    func bellsTurnedOffStayOff() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("notifications-\(UUID().uuidString).json")
        let store = NotificationStore(fileURL: url)
        _ = store.absorbYouTubeNotifications([video("a", channel: "UC1"), video("b", channel: "UC2")], now: now)
        #expect(store.channelOptIns == ["UC1", "UC2"])

        store.toggleOptIn("UC1")
        _ = store.absorbYouTubeNotifications([video("a", channel: "UC1"), video("b", channel: "UC2")], now: now)
        #expect(store.channelOptIns == ["UC2"])

        let relaunched = NotificationStore(fileURL: url)
        _ = relaunched.absorbYouTubeNotifications([video("c", channel: "UC1")], now: now)
        #expect(relaunched.channelOptIns == ["UC2"])

        // Turned on again, it is like any other.
        relaunched.toggleOptIn("UC1")
        _ = relaunched.absorbYouTubeNotifications([video("d", channel: "UC1")], now: now)
        #expect(relaunched.channelOptIns == ["UC1", "UC2"])
    }

    @Test("the ledger survives a relaunch in order")
    func ledgerPersists() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("notifications-\(UUID().uuidString).json")
        let first = NotificationStore(fileURL: url)
        first.mode = .all
        _ = first.ingest([video("a"), video("b")], now: now)

        let relaunched = NotificationStore(fileURL: url)
        #expect(relaunched.mode == .all)
        #expect(relaunched.ingest([video("a"), video("b"), video("c")], now: now).map(\.id) == ["c"])
    }
}
