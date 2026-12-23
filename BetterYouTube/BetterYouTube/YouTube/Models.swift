import Foundation

// MARK: - Domain models

struct Video: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: String
    let title: String
    let channelId: String
    let channelTitle: String
    let description: String
    let thumbnailURL: URL?
    let publishedAt: Date?
    var viewCount: Int?
    var likeCount: Int?
    var duration: String?
    /// YouTube's own category for the video ("10" music, "20" gaming…). Only the endpoints that
    /// return a full snippet carry it, and it is what the recommendations are narrowed by.
    var categoryId: String?

    var watchURL: URL? { URL(string: "https://www.youtube.com/watch?v=\(id)") }

    static func == (lhs: Video, rhs: Video) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

struct Channel: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: String
    let title: String
    let description: String
    let thumbnailURL: URL?
    var subscriberCount: Int?
    var videoCount: Int?
    /// `@handle`, where the API gave one: only `channels.list` does.
    var handle: String? = nil
}

/// A video as it sits inside a playlist.
///
/// The id here is the *playlist item's*, not the video's: it is the playlist's own handle on that
/// row, and the only thing `playlistItems.delete` accepts. The same video in two playlists has two
/// different item ids, which is why this can't just live on `Video`.
struct PlaylistEntry: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: String
    let video: Video
}

struct Playlist: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: String
    let title: String
    let description: String
    let thumbnailURL: URL?
    var itemCount: Int?
    var channelTitle: String?

    var isLikedVideos: Bool {
        id.caseInsensitiveCompare("LL") == .orderedSame ||
        id.caseInsensitiveCompare("VLLL") == .orderedSame
    }
}

struct VideoComment: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: String
    let authorName: String
    let authorAvatarURL: URL?
    let text: String
    var likeCount: Int
    let publishedAt: Date?
    var isLiked: Bool = false
    let totalReplyCount: Int
}

extension Array where Element == Video {
    /// The videos following `video` in this list — what the player queues up next.
    func after(_ video: Video) -> [Video] {
        guard let index = firstIndex(of: video) else { return [] }
        return Array(dropFirst(index + 1))
    }
}

/// What the signed-in account has rated a video — the real like on YouTube, not this device's
/// favourites list.
enum VideoRating: String, Codable, Equatable {
    case like
    case dislike
    case none
    /// What `videos.getRating` answers for a video the account has never rated in a session
    /// that isn't signed in at all.
    case unspecified
}

/// Search results can contain either a video or a channel.
enum SearchResult: Identifiable, Hashable, Sendable {
    case video(Video)
    case channel(Channel)

    var id: String {
        switch self {
        case .video(let v): return "video-\(v.id)"
        case .channel(let c): return "channel-\(c.id)"
        }
    }
}

// MARK: - YouTube Data API v3 response models

struct YTListResponse<Item: Decodable>: Decodable {
    let items: [Item]
    let nextPageToken: String?
}

struct YTThumbnail: Decodable {
    let url: URL
}

struct YTThumbnails: Decodable {
    let defaultThumb: YTThumbnail?
    let medium: YTThumbnail?
    let high: YTThumbnail?
    let standard: YTThumbnail?
    let maxres: YTThumbnail?

    enum CodingKeys: String, CodingKey {
        case defaultThumb = "default"
        case medium, high, standard, maxres
    }

    var bestURL: URL? {
        (maxres ?? standard ?? high ?? medium ?? defaultThumb)?.url
    }
}

/// `id` is a nested object on `search.list` items and on playlist-item resource references.
struct YTResourceId: Decodable {
    let kind: String?
    let videoId: String?
    let channelId: String?
    let playlistId: String?
}

struct YTSnippet: Decodable {
    let title: String?
    /// A channel's `@handle`.
    let customUrl: String?
    let categoryId: String?
    let description: String?
    let channelId: String?
    let channelTitle: String?
    let thumbnails: YTThumbnails?
    let publishedAt: String?
    let resourceId: YTResourceId?
    let videoOwnerChannelId: String?
    let videoOwnerChannelTitle: String?
}

struct YTStatistics: Decodable {
    let viewCount: String?
    let likeCount: String?
    let subscriberCount: String?
    let videoCount: String?
}

struct YTRelatedPlaylists: Decodable {
    let uploads: String?
}

struct YTContentDetails: Decodable {
    let duration: String?
    let relatedPlaylists: YTRelatedPlaylists?
    let itemCount: Int?
    let videoId: String?
}

/// `videos.list`, `channels.list` and `playlists.list` items expose `id` as a plain string.
struct YTResourceItem: Decodable {
    let id: String
    let snippet: YTSnippet?
    let statistics: YTStatistics?
    let contentDetails: YTContentDetails?
}

struct YTSearchItem: Decodable {
    let id: YTResourceId
    let snippet: YTSnippet?
}

struct YTPlaylistItemResource: Decodable {
    let id: String
    let snippet: YTSnippet?
    let contentDetails: YTContentDetails?
}

/// One row of `videos.getRating`.
struct YTRatingItem: Decodable {
    let videoId: String
    let rating: String
}

struct YTSubscriptionItem: Decodable {
    let id: String
    let snippet: YTSnippet?
}

struct YTCommentThreadItem: Decodable {
    let id: String
    let snippet: YTCommentThreadSnippet
}

struct YTCommentThreadSnippet: Decodable {
    let topLevelComment: YTCommentItem
    let totalReplyCount: Int?
}

struct YTCommentItem: Decodable {
    let id: String
    let snippet: YTCommentSnippet
}

struct YTCommentSnippet: Decodable {
    let authorDisplayName: String
    let authorProfileImageUrl: URL?
    let textDisplay: String
    let likeCount: Int
    let publishedAt: String?
    let viewerRating: String?
}

struct YTErrorResponse: Decodable {
    struct YTError: Decodable {
        /// One machine-readable cause. `reason` is what tells a scope refusal apart from the
        /// several other things Google answers 403 to — quota, disabled comments, a video that
        /// won't be rated — which the prose in `message` does not.
        struct Detail: Decodable {
            let reason: String?
        }
        let message: String
        let errors: [Detail]?
    }
    let error: YTError

    var reasons: Set<String> {
        Set(error.errors?.compactMap(\.reason) ?? [])
    }
}

// MARK: - Mapping

enum YTDateParser {
    // Format styles rather than formatters: values, safe to share between threads.
    private static let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let plain = Date.ISO8601FormatStyle()

    static func parse(_ string: String?) -> Date? {
        guard let string else { return nil }
        return (try? fractional.parse(string)) ?? (try? plain.parse(string))
    }
}

extension Video {
    init(resource: YTResourceItem) {
        self.id = resource.id
        self.title = resource.snippet?.title ?? ""
        self.channelId = resource.snippet?.channelId ?? ""
        self.channelTitle = resource.snippet?.channelTitle ?? ""
        self.description = resource.snippet?.description ?? ""
        self.thumbnailURL = resource.snippet?.thumbnails?.bestURL
        self.publishedAt = YTDateParser.parse(resource.snippet?.publishedAt)
        self.viewCount = resource.statistics?.viewCount.flatMap { Int($0) }
        self.likeCount = resource.statistics?.likeCount.flatMap { Int($0) }
        self.duration = resource.contentDetails?.duration.map(ISO8601DurationFormatter.humanReadable)
        self.categoryId = resource.snippet?.categoryId
    }

    init?(searchItem: YTSearchItem) {
        guard let videoId = searchItem.id.videoId else { return nil }
        self.id = videoId
        self.title = HTMLText.decoded(searchItem.snippet?.title ?? "")
        self.channelId = searchItem.snippet?.channelId ?? ""
        self.channelTitle = HTMLText.decoded(searchItem.snippet?.channelTitle ?? "")
        self.description = HTMLText.decoded(searchItem.snippet?.description ?? "")
        self.thumbnailURL = searchItem.snippet?.thumbnails?.bestURL
        self.publishedAt = YTDateParser.parse(searchItem.snippet?.publishedAt)
    }

    init?(playlistItem: YTPlaylistItemResource) {
        guard let videoId = playlistItem.contentDetails?.videoId ?? playlistItem.snippet?.resourceId?.videoId else {
            return nil
        }
        self.id = videoId
        self.title = playlistItem.snippet?.title ?? ""
        self.channelId = playlistItem.snippet?.videoOwnerChannelId ?? playlistItem.snippet?.channelId ?? ""
        self.channelTitle = playlistItem.snippet?.videoOwnerChannelTitle ?? playlistItem.snippet?.channelTitle ?? ""
        self.description = playlistItem.snippet?.description ?? ""
        self.thumbnailURL = playlistItem.snippet?.thumbnails?.bestURL
        self.publishedAt = YTDateParser.parse(playlistItem.snippet?.publishedAt)
    }
}

extension Channel {
    init(resource: YTResourceItem) {
        self.id = resource.id
        self.title = resource.snippet?.title ?? ""
        self.description = resource.snippet?.description ?? ""
        self.thumbnailURL = resource.snippet?.thumbnails?.bestURL
        self.subscriberCount = resource.statistics?.subscriberCount.flatMap { Int($0) }
        self.videoCount = resource.statistics?.videoCount.flatMap { Int($0) }
        self.handle = resource.snippet?.customUrl
    }

    init?(searchItem: YTSearchItem) {
        guard let channelId = searchItem.id.channelId else { return nil }
        self.id = channelId
        self.title = HTMLText.decoded(searchItem.snippet?.title ?? "")
        self.description = HTMLText.decoded(searchItem.snippet?.description ?? "")
        self.thumbnailURL = searchItem.snippet?.thumbnails?.bestURL
    }

    init?(subscription: YTSubscriptionItem) {
        guard let channelId = subscription.snippet?.resourceId?.channelId else { return nil }
        self.id = channelId
        self.title = subscription.snippet?.title ?? ""
        self.description = subscription.snippet?.description ?? ""
        self.thumbnailURL = subscription.snippet?.thumbnails?.bestURL
    }
}

extension Playlist {
    init(resource: YTResourceItem) {
        self.id = resource.id
        self.title = resource.snippet?.title ?? ""
        self.description = resource.snippet?.description ?? ""
        self.thumbnailURL = resource.snippet?.thumbnails?.bestURL
        self.itemCount = resource.contentDetails?.itemCount
        self.channelTitle = resource.snippet?.channelTitle
    }
}

extension VideoComment {
    init(thread: YTCommentThreadItem) {
        self.init(
            item: thread.snippet.topLevelComment,
            totalReplyCount: thread.snippet.totalReplyCount ?? 0
        )
    }

    init(item: YTCommentItem, totalReplyCount: Int = 0) {
        let snippet = item.snippet
        self.id = item.id
        self.authorName = snippet.authorDisplayName
        self.authorAvatarURL = snippet.authorProfileImageUrl
        self.text = snippet.textDisplay
        self.likeCount = snippet.likeCount
        self.isLiked = snippet.viewerRating == "like"
        self.publishedAt = YTDateParser.parse(snippet.publishedAt)
        self.totalReplyCount = totalReplyCount
    }
}
