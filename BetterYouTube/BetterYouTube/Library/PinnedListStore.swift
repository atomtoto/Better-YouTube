import Combine
import Foundation

/// Which list the user put beside the app's sections, if any. One at a time: a tab bar has room
/// for one more, not for a shelf of them.
///
/// Kept in the defaults, on this device only, as the other choices about the tab bar are. A demo
/// keeps its own, so the real one — a private playlist, perhaps — is never shown in it.
@MainActor
final class PinnedListStore: ObservableObject {
    static let shared = PinnedListStore()

    /// The demo's choice, which goes with it.
    static let demoStorageKey = "demo_tab_bar_list"

    /// The videos at the head of a playlist, for what they are about.
    typealias Reader = @Sendable (_ playlistID: String) async throws -> [Video]

    @Published private(set) var list: PinnedList?

    private let defaults: UserDefaults
    private let videos: Reader
    private var storageKey: String {
        DemoMode.isRunning ? Self.demoStorageKey : Preferences.Key.tabBarList.rawValue
    }

    /// The defaults are the app's own unless handed in, which is what the tests do.
    init(
        defaults: UserDefaults = .standard,
        videos: @escaping Reader = {
            try await YouTubeAPIService.shared.videos(inPlaylist: $0, pageToken: nil).items
        }
    ) {
        self.defaults = defaults
        self.videos = videos
        reload()
    }

    /// Reads the choice again — the real one or the demo's, whichever is current.
    func reload() {
        let stored = defaults.data(forKey: storageKey)
            .flatMap { try? JSONDecoder().decode(PinnedList.self, from: $0) }
        if stored != list { list = stored }
    }

    func isPinned(_ other: PinnedList) -> Bool { list?.id == other.id }

    /// Takes the place of the list that was there. `nil` leaves none.
    func pin(_ new: PinnedList?) {
        var new = new
        // Choosing the playlist already there keeps what was read about it.
        if case .playlist(let playlist, nil)? = new, case .playlist(_, let categoryID)? = list, new?.id == list?.id {
            new = .playlist(playlist, categoryID: categoryID)
        }
        save(new)
        Task { await learnSymbol() }
    }

    func toggle(_ other: PinnedList) {
        pin(isPinned(other) ? nil : other)
    }

    /// Keeps the chosen playlist's name and artwork as YouTube has them now.
    func update(_ playlist: Playlist) {
        guard case .playlist(let current, let categoryID)? = list, current.id == playlist.id else { return }
        save(.playlist(current.updated(with: playlist), categoryID: categoryID))
    }

    func update(from playlists: [Playlist]) {
        for playlist in playlists { update(playlist) }
    }

    /// For a playlist whose title says nothing about it, reads what its first videos are about:
    /// 2 quota units, once. One that can't be read keeps the generic symbol for now.
    func learnSymbol() async {
        guard case .playlist(let playlist, nil)? = list, PlaylistSymbol.match(title: playlist.title) == nil,
              let first = try? await videos(playlist.id),
              first.contains(where: { $0.categoryId != nil }),
              // Still the one chosen, after the wait.
              case .playlist(let current, nil)? = list, current.id == playlist.id else { return }
        save(.playlist(current, categoryID: PlaylistSymbol.dominantCategory(of: first) ?? ""))
    }

    /// Only a change is published: each one draws the tab bar again.
    private func save(_ new: PinnedList?) {
        guard new != list else { return }
        list = new
        if let new, let data = try? JSONEncoder().encode(new) {
            defaults.set(data, forKey: storageKey)
        } else {
            defaults.removeObject(forKey: storageKey)
        }
    }
}
