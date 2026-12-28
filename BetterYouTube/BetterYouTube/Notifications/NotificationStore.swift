import Foundation

/// One entry in the in-app notification inbox.
struct NotificationItem: Identifiable, Codable, Equatable, Hashable {
    let id: String
    let videoId: String
    let title: String
    let channelId: String
    let channelTitle: String
    let thumbnailURL: URL?
    let date: Date
    var isRead: Bool

    var video: Video {
        Video(id: videoId, title: title, channelId: channelId, channelTitle: channelTitle,
              description: "", thumbnailURL: thumbnailURL, publishedAt: nil)
    }

    init(video: Video, date: Date = Date()) {
        self.id = video.id
        self.videoId = video.id
        self.title = video.title
        self.channelId = video.channelId
        self.channelTitle = video.channelTitle
        self.thumbnailURL = video.thumbnailURL
        self.date = video.publishedAt ?? date
        self.isRead = false
    }
}

enum NotificationMode: String, Codable, CaseIterable, Identifiable {
    case off
    case all
    case selected

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: return String(localized: "Off")
        case .all: return String(localized: "All Subscriptions")
        case .selected: return String(localized: "Selected Channels")
        }
    }
}

/// Notification preferences, the seen-video ledger used to detect new uploads, and the inbox.
@MainActor
final class NotificationStore: ObservableObject {
    static let shared = NotificationStore(fileURL: DemoMode.storeFile("notifications.json"))

    @Published var mode: NotificationMode { didSet { persist() } }
    @Published private(set) var channelOptIns: Set<String> = []
    /// Channels whose bell was turned off here. YouTube's inbox goes on naming them, and the next
    /// import, a quarter of an hour later, would turn it back on without this.
    private var channelOptOuts: Set<String> = []
    @Published private(set) var items: [NotificationItem] = []
    @Published private(set) var isImportingYouTube = false
    @Published private(set) var lastYouTubeImport: YouTubeImport?
    @Published private(set) var lastYouTubeImportDate: Date?
    @Published var automaticallyImportYouTube = UserDefaults.standard.object(forKey: Preferences.Key.autoImportYouTubeNotifications.rawValue) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(
                automaticallyImportYouTube,
                forKey: Preferences.Key.autoImportYouTubeNotifications.rawValue
            )
        }
    }
    private var lastYouTubeAttempt: Date?

    func importYouTubeIfDue() async {
        guard automaticallyImportYouTube, !isImportingYouTube else { return }
        // The clock first, because it is free and the session check is not: `refresh` reads every
        // cookie out of WebKit, and this is called once a minute while the app is on screen for an
        // import that happens every fifteen. Asking it whether the time has come before paying
        // for the answer is the whole of the ordering.
        let interval: TimeInterval = lastYouTubeImport?.failure == nil ? 15 * 60 : 60
        guard lastYouTubeAttempt.map({ Date().timeIntervalSince($0) >= interval }) ?? true else { return }
        await YouTubeWebSession.shared.refresh()
        guard YouTubeWebSession.shared.isSignedIn else { return }
        _ = await importFromYouTube(enableNotifications: false)
    }

    /// Video IDs already accounted for, so a video is only ever announced once.
    private var seenVideoIds: Set<String> = []
    /// The same IDs, least recently seen first — what decides which ones the cap forgets.
    ///
    /// A `Set` has no order, and trimming one with `prefix` dropped arbitrary IDs, recent ones
    /// included. A forgotten ID that is still in a channel's latest uploads reads as new on the
    /// next check, and was announced a second time.
    private var seenOrder: [String] = []
    /// Videos removed from the inbox, oldest first. YouTube's own inbox keeps them for weeks,
    /// and the next import would put each one straight back without this.
    private var dismissedOrder: [String] = []
    /// Channels whose uploads have been read at least once. The first read of a channel only
    /// records what it already has — otherwise turning the bell on for it, or a check that
    /// reaches it for the first time, would announce its back catalogue as new.
    private var knownChannels: Set<String> = []
    /// The first sync only records what already exists — otherwise every back-catalogue
    /// video would arrive as a notification at once.
    private var hasBootstrapped = false

    private static let seenLimit = 2_000
    private static let dismissedLimit = 1_000
    /// A channel read for the first time still announces what it uploaded within this window:
    /// that is news, where the rest of its latest uploads are not.
    private static let freshUploadWindow: TimeInterval = 24 * 60 * 60

    private struct Snapshot: Codable {
        var mode: NotificationMode
        var channelOptIns: Set<String>
        var items: [NotificationItem]
        /// Oldest first. Files written before the ledger was ordered hold a set's array here,
        /// which decodes the same way.
        var seenVideoIds: [String]
        var hasBootstrapped: Bool
        var knownChannels: Set<String>?
        /// Oldest first. Absent from files written before removals were remembered.
        var dismissedVideoIds: [String]?
        /// Absent from files written before a bell turned off was remembered.
        var channelOptOuts: Set<String>?
        /// Absent from files written before channels took turns.
        var lastChannelChecked: String?
    }

    private var fileURL: URL

    /// Internal rather than private so tests can point a store at a file of their own.
    init(fileURL: URL) {
        self.fileURL = fileURL
        self.mode = .off
        load()
    }

    /// Moves the inbox and its ledger onto another file — the demo's, or back to the real one —
    /// and reads it. The one left behind is already saved: every change is written as it happens.
    func useFile(_ url: URL) {
        guard url != fileURL else { return }
        fileURL = url
        channelOptIns = []
        channelOptOuts = []
        items = []
        seenOrder = []
        seenVideoIds = []
        dismissedOrder = []
        hasBootstrapped = false
        knownChannels = []
        lastChannelChecked = nil
        lastYouTubeImport = nil
        lastYouTubeImportDate = nil
        load()
    }

    private func load() {
        guard let snapshot = StoredFile.read(Snapshot.self, from: fileURL) else {
            if mode != .off { mode = .off }
            return
        }
        channelOptIns = snapshot.channelOptIns
        channelOptOuts = snapshot.channelOptOuts ?? []
        items = snapshot.items
        seenOrder = snapshot.seenVideoIds
        seenVideoIds = Set(snapshot.seenVideoIds)
        dismissedOrder = snapshot.dismissedVideoIds ?? []
        hasBootstrapped = snapshot.hasBootstrapped
        knownChannels = snapshot.knownChannels ?? []
        lastChannelChecked = snapshot.lastChannelChecked
        // Last: its observer saves, and by now everything it saves is what was read.
        if mode != snapshot.mode { mode = snapshot.mode }
    }

    /// The demo's inbox: a few of its catalogue's latest uploads, as if they had just come in.
    func furnishForDemo(_ videos: [Video]) {
        items = videos.map { NotificationItem(video: $0, date: $0.publishedAt ?? Date()) }
        markSeen(videos.map(\.id))
        hasBootstrapped = true
        persist()
    }

    // MARK: Checking for new uploads

    private static let lastCheckKey = "notifications_last_upload_check"
    /// The least time between two automatic checks. Coming back to the app is one of the
    /// triggers, and each check reads every channel it covers — about a quota unit apiece.
    static let minimumCheckInterval: TimeInterval = 30 * 60

    /// Whether an automatic check is allowed yet. Pulling to refresh skips this.
    var isUploadCheckDue: Bool {
        guard let last = UserDefaults.standard.object(forKey: Self.lastCheckKey) as? Date else { return true }
        return Date().timeIntervalSince(last) >= Self.minimumCheckInterval
    }

    func recordUploadCheck(at date: Date = Date()) {
        UserDefaults.standard.set(date, forKey: Self.lastCheckKey)
    }

    /// Where the last check stopped, for the next one to go on from — see `channelsToCheck`.
    private var lastChannelChecked: String?

    /// The channels a check should read, in the order they should be read.
    ///
    /// One check reads a fixed number of channels, each being paid for. With more than that, the
    /// ones you rang the bell for are read every time and the others take turns, each check going
    /// on from where the last one stopped: an upload may be found a check or two later, but no
    /// channel is left out for good. With so many bells that the others would hardly get a turn,
    /// they all take turns.
    func channelsToCheck(subscriptions: [String], limit: Int = YouTubeAPIService.feedChannelLimit) -> [String] {
        guard mode != .off else { return [] }
        let optedIn = channelOptIns.sorted()
        let others = mode == .all ? subscriptions.filter { !channelOptIns.contains($0) } : []
        guard optedIn.count + others.count > limit else { return optedIn + others }
        guard optedIn.count <= limit / 2 else { return turn(of: optedIn + others, taking: limit) }
        return optedIn + turn(of: others, taking: limit - optedIn.count)
    }

    private func turn(of channels: [String], taking count: Int) -> [String] {
        let start = lastChannelChecked.flatMap { channels.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
        return Array((channels[start...] + channels[..<start]).prefix(count))
    }

    /// Says how far a check got, once it has been read.
    func recordChannelsChecked(_ channels: [String]) {
        lastChannelChecked = channels.last
        persist()
    }

    var unreadCount: Int { items.filter { !$0.isRead }.count }

    var isEnabled: Bool { mode != .off }

    // MARK: Per-channel opt-in

    func isEnabled(for channelId: String) -> Bool {
        switch mode {
        case .off: return false
        case .all: return true
        case .selected: return channelOptIns.contains(channelId)
        }
    }

    func isOptedIn(_ channelId: String) -> Bool {
        channelOptIns.contains(channelId)
    }

    func toggleOptIn(_ channelId: String) {
        if channelOptIns.contains(channelId) {
            channelOptIns.remove(channelId)
            channelOptOuts.insert(channelId)
        } else {
            channelOptIns.insert(channelId)
            channelOptOuts.remove(channelId)
            // Opting a channel in implies wanting notifications at all.
            if mode == .off { mode = .selected }
        }
        persist()
    }

    // MARK: Inbox

    /// Records `videos` as seen and returns the ones that are genuinely new *and* opted in.
    func ingest(_ videos: [Video], now: Date = Date()) -> [Video] {
        let unseen = videos.filter { !seenVideoIds.contains($0.id) }
        let newcomers = Set(videos.map(\.channelId)).subtracting(knownChannels)
        markSeen(videos.map(\.id))
        knownChannels.formUnion(videos.map(\.channelId).filter { !$0.isEmpty })

        guard hasBootstrapped else {
            hasBootstrapped = true
            persist()
            return []
        }

        let announced = unseen.filter { video in
            guard isEnabled(for: video.channelId) else { return false }
            guard newcomers.contains(video.channelId) else { return true }
            // A channel read for the first time: only what it uploaded just now is news.
            guard let published = video.publishedAt else { return false }
            return now.timeIntervalSince(published) < Self.freshUploadWindow
        }
        if !announced.isEmpty {
            items.insert(contentsOf: announced.map { NotificationItem(video: $0) }, at: 0)
            if items.count > 100 { items.removeLast(items.count - 100) }
        }
        persist()
        return announced
    }

    /// Adds IDs to the ledger, or moves them to its recent end if they are already there, then
    /// forgets the least recently seen beyond the cap. A video still among a channel's latest
    /// uploads is seen again on every check, so it is never the one forgotten.
    private func markSeen(_ ids: [String]) {
        let batch = Set(ids)
        guard !batch.isEmpty else { return }
        seenOrder.removeAll { batch.contains($0) }
        var appended = Set<String>()
        for id in ids where appended.insert(id).inserted { seenOrder.append(id) }
        seenVideoIds.formUnion(batch)

        let overflow = seenOrder.count - Self.seenLimit
        if overflow > 0 {
            seenVideoIds.subtract(seenOrder.prefix(overflow))
            seenOrder.removeFirst(overflow)
        }
    }

    // MARK: YouTube's own notifications

    /// What reading YouTube's notification inbox turned up.
    struct YouTubeImport: Equatable {
        var notifications = 0
        var channels = 0
        var failure: String?
    }

    /// Reads the account's real notification inbox through the web session, and takes two things
    /// from it: the notifications themselves, and the channels behind them.
    ///
    /// The second is the answer to "which channels have the bell on", arrived at sideways. The
    /// Data API cannot say: a subscription resource carries `contentDetails.activityType`, a
    /// leftover from when the choice was uploads-or-everything, and nothing that maps to the
    /// bell's three settings. But a channel only reaches this inbox *because* its bell is on, so
    /// the channels that appear here are the ones you asked to hear about — with the one gap
    /// that a channel which hasn't uploaded lately isn't in the list to be found.
    func importFromYouTube(enableNotifications: Bool = true) async -> YouTubeImport {
        guard !isImportingYouTube else { return YouTubeImport(failure: String(localized: "An import is already in progress.")) }
        isImportingYouTube = true
        lastYouTubeAttempt = Date()
        defer { isImportingYouTube = false }
        let result = await performYouTubeImport(enableNotifications: enableNotifications)
        lastYouTubeImport = result
        if result.failure == nil { lastYouTubeImportDate = Date() }
        await NotificationService.shared.updateBadge()
        return result
    }

    private func performYouTubeImport(enableNotifications: Bool) async -> YouTubeImport {
        do {
            let ids = try await YouTubeFeedReader.notifications.harvest(from: YouTubeWebSession.notificationsURL)
            guard !ids.isEmpty else { return YouTubeImport() }
            let videos = try await YouTubeAPIService.shared.videos(ids: ids)
            guard !videos.isEmpty else {
                return YouTubeImport(failure: YouTubeFeedIssue.nothingFound.localizedDescription)
            }

            if enableNotifications, mode == .off { mode = .selected }
            let absorbed = absorbYouTubeNotifications(videos)
            await NotificationService.shared.announce(absorbed.announced)
            let channels = Set(videos.map(\.channelId).filter { !$0.isEmpty })
            return YouTubeImport(notifications: absorbed.count, channels: channels.count)
        } catch {
            return YouTubeImport(failure: error.localizedDescription)
        }
    }

    /// Adds what YouTube's inbox holds to this one, turns the bell on for the channels behind it,
    /// and returns how many notifications were new here, and which of them are news.
    ///
    /// Most of what YouTube lists is old: it lands in the inbox read, and counted as seen —
    /// announcing it would be the app shouting yesterday's news. An upload of the last day that
    /// the app hadn't come across is news, though, and this is often what finds it first. Filed
    /// away as read, it was never announced at all, by this or by the check that came after it.
    /// The ones you removed stay removed: YouTube still lists them, and the check runs every
    /// quarter of an hour.
    func absorbYouTubeNotifications(_ videos: [Video], now: Date = Date()) -> (count: Int, announced: [Video]) {
        channelOptIns.formUnion(Set(videos.map(\.channelId).filter { !$0.isEmpty }).subtracting(channelOptOuts))

        let skipped = Set(items.map(\.id)).union(dismissedOrder)
        let imported = videos.filter { !skipped.contains($0.id) }
        let announced = imported.filter { video in
            guard hasBootstrapped, !seenVideoIds.contains(video.id), isEnabled(for: video.channelId),
                  let published = video.publishedAt else { return false }
            return now.timeIntervalSince(published) < Self.freshUploadWindow
        }
        let news = Set(announced.map(\.id))

        items.append(contentsOf: imported.map { video in
            var item = NotificationItem(video: video)
            item.isRead = !news.contains(video.id)
            return item
        })
        items.sort { $0.date > $1.date }
        if items.count > 100 { items.removeLast(items.count - 100) }

        markSeen(videos.map(\.id))
        hasBootstrapped = true
        persist()
        return (imported.count, announced)
    }

    func markRead(_ item: NotificationItem) {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[index].isRead = true
        persist()
    }

    func markAllRead() {
        for index in items.indices { items[index].isRead = true }
        persist()
    }

    func remove(at offsets: IndexSet) {
        markDismissed(offsets.map { items[$0].videoId })
        items.remove(atOffsets: offsets)
        persist()
    }

    func clear() {
        markDismissed(items.map(\.videoId))
        items.removeAll()
        persist()
    }

    private func markDismissed(_ ids: [String]) {
        let batch = Set(ids)
        dismissedOrder.removeAll { batch.contains($0) }
        dismissedOrder.append(contentsOf: ids)
        if dismissedOrder.count > Self.dismissedLimit {
            dismissedOrder.removeFirst(dismissedOrder.count - Self.dismissedLimit)
        }
    }

    /// The inbox, the opt-ins, the ledger of what has been seen — all of it. For the reset in
    /// Settings. `hasBootstrapped` goes back to false on purpose: the next check should learn
    /// what already exists rather than announce a back catalogue all at once.
    func eraseEverything() {
        items = []
        channelOptIns = []
        channelOptOuts = []
        seenVideoIds = []
        seenOrder = []
        dismissedOrder = []
        knownChannels = []
        lastChannelChecked = nil
        hasBootstrapped = false
        mode = .off
        automaticallyImportYouTube = true
        lastYouTubeImport = nil
        lastYouTubeImportDate = nil
        UserDefaults.standard.removeObject(forKey: Self.lastCheckKey)
        persist()
    }

    private func persist() {
        let snapshot = Snapshot(
            mode: mode,
            channelOptIns: channelOptIns,
            items: items,
            seenVideoIds: seenOrder,
            hasBootstrapped: hasBootstrapped,
            knownChannels: knownChannels,
            dismissedVideoIds: dismissedOrder,
            channelOptOuts: channelOptOuts,
            lastChannelChecked: lastChannelChecked
        )
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }
}
