import Foundation
import Testing
@testable import BetterYouTube

struct PlaylistSymbolTests {
    @Test("a title says what its playlist is about, in the app's languages", arguments: [
        ("Chill Lo-Fi", "music.note"),
        ("Mes chansons préférées", "music.note"),
        ("Canciones", "music.note"),
        ("Jeux-vidéo", "gamecontroller.fill"),
        ("Recettes faciles", "fork.knife"),
        ("Yoga du matin", "figure.mind.and.body"),
        ("Séances de musculation", "figure.strengthtraining.traditional"),
        ("VOYAGES", "airplane"),
        ("Cours de maths", "atom"),
        ("Histoire", "graduationcap.fill"),
        ("🎸", "music.note"),
        ("Week-end ✈️", "airplane"),
    ])
    func titles(title: String, symbol: String) {
        #expect(PlaylistSymbol.match(title: title) == symbol)
    }

    /// Words are matched whole: "Start" is not art, and "Cartoons" is not a car.
    @Test("a word inside another says nothing", arguments: ["Start here", "Cartoons", "Scathing", "My stuff", ""])
    func unrelated(title: String) {
        #expect(PlaylistSymbol.match(title: title) == nil)
    }

    @Test("the category speaks only for a title that says nothing")
    func categories() {
        #expect(PlaylistSymbol.symbol(title: "My stuff", categoryID: "20") == "gamecontroller.fill")
        #expect(PlaylistSymbol.symbol(title: "Music", categoryID: "20") == "music.note")
        #expect(PlaylistSymbol.symbol(title: "My stuff", categoryID: nil) == PlaylistSymbol.generic)
        #expect(PlaylistSymbol.symbol(title: "My stuff", categoryID: "") == PlaylistSymbol.generic)
        #expect(PlaylistSymbol.symbol(title: "My stuff", categoryID: "22") == PlaylistSymbol.generic)
    }

    @Test("a category stands out when at least half the videos that have one share it")
    func dominantCategory() {
        #expect(PlaylistSymbol.dominantCategory(of: videos(["10", "10", "20", nil, nil])) == "10")
        #expect(PlaylistSymbol.dominantCategory(of: videos(["10", "20", "17"])) == nil)
        #expect(PlaylistSymbol.dominantCategory(of: videos([nil])) == nil)
        #expect(PlaylistSymbol.dominantCategory(of: []) == nil)
    }
}

@MainActor
struct PinnedListStoreTests {
    private let suite = "PinnedListStoreTests.\(UUID().uuidString)"

    @Test("the choice is kept for the next launch, one list at a time")
    func keepsOneChoice() throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PinnedListStore(defaults: defaults, videos: { _ in [] })
        #expect(store.list == nil)

        store.pin(.favorites)
        store.pin(.playlist(playlist(title: "Music")))
        #expect(!store.isPinned(.favorites))
        #expect(PinnedListStore(defaults: defaults).list == .playlist(playlist(title: "Music")))

        store.toggle(.playlist(playlist(title: "Music")))
        #expect(store.list == nil)
        #expect(PinnedListStore(defaults: defaults).list == nil)
    }

    @Test("a reset of the preferences forgets it")
    func reset() throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PinnedListStore(defaults: defaults, videos: { _ in [] })
        store.pin(.downloads)

        AppReset.erasePreferences(in: defaults)
        store.reload()

        #expect(store.list == nil)
    }

    @Test("a fresh reading of the playlist renames it, and keeps what it leaves blank")
    func update() throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PinnedListStore(defaults: defaults, videos: { _ in [] })
        store.pin(.playlist(playlist(title: "Music", description: "All of it")))

        store.update(playlist(id: "other", title: "Another"))
        store.update(playlist(title: "Music 2026"))

        #expect(store.list == .playlist(playlist(title: "Music 2026", description: "All of it")))
    }

    @Test("a title that says nothing has its videos read, once")
    func learnsSymbol() async throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let read = videos(["20", "20", "10"])
        let store = PinnedListStore(defaults: defaults, videos: { _ in read })
        store.pin(.playlist(playlist(title: "My stuff")))

        await store.learnSymbol()

        #expect(store.list?.symbol == "gamecontroller.fill")
        #expect(PinnedListStore(defaults: defaults).list == store.list)
        // Chosen again, from a list that knows nothing of it, it keeps what was read.
        store.pin(.playlist(playlist(title: "My stuff")))
        #expect(store.list?.symbol == "gamecontroller.fill")
    }

    @Test("a playlist that can't be read keeps the generic symbol, to be tried again")
    func unreadable() async throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PinnedListStore(defaults: defaults, videos: { _ in throw URLError(.notConnectedToInternet) })
        store.pin(.playlist(playlist(title: "My stuff")))

        await store.learnSymbol()

        #expect(store.list == .playlist(playlist(title: "My stuff"), categoryID: nil))
        #expect(store.list?.symbol == PlaylistSymbol.generic)
    }
}

private func playlist(id: String = "PL1", title: String, description: String = "") -> Playlist {
    Playlist(id: id, title: title, description: description, thumbnailURL: nil)
}

private func videos(_ categories: [String?]) -> [Video] {
    categories.enumerated().map { index, category in
        Video(id: "\(index)", title: "", channelId: "", channelTitle: "", description: "",
              thumbnailURL: nil, publishedAt: nil, categoryId: category)
    }
}
