import Foundation

/// The one list the user keeps beside the app's own sections — a tab of the tab bar, a row of the
/// Mac's sidebar: one of the app's lists, or any YouTube playlist.
enum PinnedList: Codable, Equatable, Sendable {
    case watchLater, likedVideos, favorites, history, downloads
    /// A playlist as it was last known. `categoryID` is YouTube's category for most of its videos,
    /// read for a title that says nothing about them: `nil` until then, empty when none stands out.
    case playlist(Playlist, categoryID: String? = nil)

    /// The app's own lists, in the order Settings offers them.
    static let appLists: [PinnedList] = [.watchLater, .likedVideos, .favorites, .history, .downloads]

    /// What tells one list from another, whatever has since been learnt about it.
    var id: String {
        switch self {
        case .watchLater: "watchLater"
        case .likedVideos: "likedVideos"
        case .favorites: "favorites"
        case .history: "history"
        case .downloads: "downloads"
        case .playlist(let playlist, _): "playlist." + playlist.id
        }
    }

    var title: String {
        switch self {
        case .watchLater: String(localized: "Watch Later")
        case .likedVideos: String(localized: "Liked Videos")
        case .favorites: String(localized: "Favorites")
        case .history: String(localized: "History")
        case .downloads: String(localized: "Downloads")
        case .playlist(let playlist, _): playlist.title.isEmpty ? String(localized: "Playlist") : playlist.title
        }
    }

    /// The title under the tab's icon. The app's lists whose name would be cut off there have a
    /// shorter one; a playlist keeps its own, which the system shortens if it must.
    var tabTitle: String {
        switch self {
        case .watchLater: String(localized: "Later")
        case .likedVideos: String(localized: "Liked")
        case .downloads: String(localized: "Downloads.tabTitle", defaultValue: "Downloads")
        case .favorites, .history, .playlist: title
        }
    }

    /// The app's lists wear the symbols Library gives them; a playlist one that says what it is
    /// about.
    var symbol: String {
        switch self {
        case .watchLater: "clock.fill"
        case .likedVideos: "hand.thumbsup.fill"
        case .favorites: "heart.fill"
        case .history: "arrow.counterclockwise"
        case .downloads: "arrow.down.circle.fill"
        case .playlist(let playlist, let categoryID):
            PlaylistSymbol.symbol(title: playlist.title, categoryID: categoryID)
        }
    }
}

extension Playlist {
    /// This playlist as another reading of it has it. What that one leaves blank — youtube.com's
    /// page gives no description — is kept from this one.
    func updated(with other: Playlist) -> Playlist {
        Playlist(
            id: id,
            title: other.title.isEmpty ? title : other.title,
            description: other.description.isEmpty ? description : other.description,
            thumbnailURL: other.thumbnailURL ?? thumbnailURL,
            itemCount: other.itemCount ?? itemCount,
            channelTitle: other.channelTitle ?? channelTitle
        )
    }
}

/// The symbol that says what a playlist is about: read off its title, in the app's languages and
/// its emoji, or else off the category YouTube gives most of its videos.
enum PlaylistSymbol {
    static let generic = "play.square.stack.fill"

    static func symbol(title: String, categoryID: String?) -> String {
        match(title: title) ?? categoryID.flatMap { categories[$0] } ?? generic
    }

    /// The first subject the title names, if it names one.
    static func match(title: String) -> String? {
        let folded = title.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        // With and without hyphens, so that "Lo-Fi" reads as "lofi" and "Jeux-vidéo" as "jeux".
        let words = Set([folded, folded.replacingOccurrences(of: "-", with: "")].flatMap { text in
            text.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        })
        let scalars = Set(title.unicodeScalars)
        return subjects.first { subject in
            subject.words.split(separator: " ").contains { word in
                words.contains(String(word)) || words.contains(word + "s")
            } || subject.emoji.unicodeScalars.contains { scalars.contains($0) }
        }?.symbol
    }

    /// The category at least half of these videos are in, of those that have one.
    static func dominantCategory(of videos: [Video]) -> String? {
        let ids = videos.compactMap(\.categoryId)
        let counts = Dictionary(ids.map { ($0, 1) }, uniquingKeysWith: +)
        guard let top = counts.max(by: { $0.value < $1.value }), top.value * 2 > ids.count else { return nil }
        return top.key
    }

    /// In the order they are tried: a title naming two takes the first, so "video game music" is
    /// music and "cooking course" is cooking. Words are written without accents, and match their
    /// plural in -s as well. Emoji are single characters, without the ones that only style them.
    private static let subjects: [(symbol: String, words: String, emoji: String)] = [
        ("music.note",
         "music musique musica song chanson cancion canciones mix lofi rap hiphop rnb rock pop jazz metal techno electro edm classical classique concert album remix karaoke piano guitar guitare soundtrack ost beats hits chill acoustic acoustique reggae blues",
         "🎵🎶🎧🎤🎸🎹🎷🎺🎻🥁"),
        ("gamecontroller.fill",
         "gaming game jeu jeux juego gameplay gamer minecraft fortnite roblox zelda mario pokemon speedrun esport valorant playstation xbox nintendo",
         "🎮🕹👾"),
        ("fork.knife",
         "cooking cook cuisine cocina recette recipe receta patisserie baking food",
         "🍳🍲🍰🍕🍔🥗🍜"),
        ("figure.mind.and.body",
         "yoga meditation meditacion mindfulness",
         "🧘"),
        ("moon.zzz.fill",
         "sleep sommeil dormir relax relaxation asmr",
         "😴💤"),
        ("figure.strengthtraining.traditional",
         "fitness workout muscu musculation gym entrainement exercice exercise ejercicio cardio hiit abdos",
         "💪🏋"),
        ("sportscourt.fill",
         "sport football foot soccer futbol basket basketball nba tennis rugby cycling velo running golf boxing boxe mma ufc f1 ski surf skate climbing escalade",
         "⚽🏀🏈⚾🎾🏐🏉🚴⛷🏄"),
        ("car.fill",
         "car auto automobile voiture moto coche motorcycle",
         "🚗🚘🏎🏍"),
        ("airplane",
         "travel voyage viaje trip tourisme tourism",
         "✈🌍🌎🌏🧳🏝"),
        ("pawprint.fill",
         "animal animaux pet chat cat dog chien gato perro",
         "🐶🐱🐾🐕🐈"),
        ("teddybear.fill",
         "kid enfant nino comptine bebe",
         "🧸👶"),
        ("chevron.left.forwardslash.chevron.right",
         "code coding programming programmation programacion developer dev swift swiftui python javascript linux",
         "💻"),
        ("moon.stars.fill",
         "space espace espacio astronomy astronomie nasa spacex cosmos universe univers",
         "🚀🔭🪐🌌"),
        ("atom",
         "science ciencia physics physique fisica math maths chimie chemistry biology biologie",
         "🔬⚛🧪🧬"),
        ("desktopcomputer",
         "tech technology technologie tecnologia apple android",
         "📱🖥"),
        ("film.fill",
         "film movie cinema pelicula trailer anime animation",
         "🎬🎥🎞"),
        ("tv.fill",
         "serie show tv",
         "📺"),
        ("face.smiling",
         "comedy humour humor funny drole rire meme sketch",
         "😂🤣"),
        ("newspaper.fill",
         "news actu actualite noticia politics politique",
         "📰🗞"),
        ("mic.fill",
         "podcast interview",
         "🎙"),
        ("chart.line.uptrend.xyaxis",
         "finance invest investing investissement crypto bourse money argent trading",
         "💰💸📈"),
        ("paintpalette.fill",
         "art drawing dessin painting peinture design",
         "🎨🖌"),
        ("camera.fill",
         "photo photography photographie",
         "📷📸"),
        ("hammer.fill",
         "diy bricolage woodworking repair reparation maker renovation",
         "🔨🛠🪚🔧"),
        ("leaf.fill",
         "nature garden gardening jardin jardinage plante plant",
         "🌿🌱🌳🪴"),
        ("tshirt.fill",
         "makeup maquillage beauty beaute fashion moda",
         "💄👗"),
        ("graduationcap.fill",
         "course cours curso lesson lecon tutorial tuto learn learning apprendre education school ecole study revision history histoire",
         "🎓🏫"),
        ("book.fill",
         "book livre libro reading",
         "📚📖"),
        ("star.fill",
         "favorite favourite favori best top",
         "⭐🌟"),
    ]

    /// YouTube's video categories that say what a video is about. "People & Blogs" and the like
    /// say nothing, and are left to the generic symbol.
    private static let categories = [
        "1": "film.fill",
        "2": "car.fill",
        "10": "music.note",
        "15": "pawprint.fill",
        "17": "sportscourt.fill",
        "19": "airplane",
        "20": "gamecontroller.fill",
        "23": "face.smiling",
        "24": "popcorn.fill",
        "25": "newspaper.fill",
        "26": "wand.and.stars",
        "27": "graduationcap.fill",
        "28": "atom",
    ]
}
