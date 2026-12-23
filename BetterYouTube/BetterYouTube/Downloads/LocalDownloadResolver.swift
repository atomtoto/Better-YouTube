import AVFoundation
import Foundation
import Network
import YouTubeKit

/// No remote fallback: only YouTube receives extraction and media requests.
actor LocalDownloadResolver {
    static let shared = LocalDownloadResolver()

    /// What YouTube offers for a video, read on the device. YouTubeKit's extractor is a class that
    /// isn't safe to share and does its own asynchronous work, so it is made, used and let go in
    /// one call away from the actor; only the streams it finds — plain values — come back.
    ///
    /// A video served with preroll ads hands out URLs that answer 403 until those ads could have
    /// been skipped, and asking too early can keep them failing for their whole lifetime. Waiting
    /// here is what stops the length probe and every chunk after it from meeting that 403.
    nonisolated private static func streams(for videoID: String) async throws -> [YouTubeKit.Stream] {
        let streams = try await YouTube(videoID: videoID, methods: [.local]).streams
        if let latest = streams.max(by: { $0.availableAt < $1.availableAt }) {
            try await latest.waitUntilAvailable()
        }
        return streams
    }

    /// Resolves one muxed H.264/AAC stream that AVPlayer can keep feeding while WebKit is
    /// suspended by iOS. This is prepared in the foreground and used only when the app leaves it.
    func resolvePlaybackURL(videoID: String, maxHeight: Int = 720) async throws -> URL {
        let streams = try await Self.streams(for: videoID)
        try Task.checkCancellation()
        let candidates = streams.map { stream in
            LocalMediaCandidate(
                url: stream.url,
                height: stream.videoResolution,
                bitrate: stream.bitrate ?? 0,
                hasVideo: stream.includesVideoTrack,
                hasAudio: stream.includesAudioTrack,
                compatible: stream.fileExtension == .mp4
                    && stream.videoCodec == .avc1
                    && stream.audioCodec == .mp4a
            )
        }
        guard let url = Self.progressivePlaybackURL(candidates, maxHeight: maxHeight) else {
            throw DownloadError.service(String(localized: "No native background stream is available for this video."))
        }
        return url
    }

    /// A compact audio track for a watch download. The watch receives the short-lived CDN URL
    /// and transfers the bytes itself, then plays the saved M4A without the phone.
    func resolveWatchAudio(videoID: String) async throws -> (url: URL, byteCount: Int64) {
        let url = try await resolveAudioPlaybackURL(videoID: videoID)
        let length = try await Self.contentLength(url, wifiOnly: false)
        return (url, length)
    }

    /// Audio playback needs neither a visible web view nor a full video download.
    func resolveAudioPlaybackURL(videoID: String) async throws -> URL {
        let streams = try await Self.streams(for: videoID)
        try Task.checkCancellation()
        guard let audio = streams.filter({
            $0.includesAudioTrack && !$0.includesVideoTrack
                && $0.audioCodec == .mp4a && $0.fileExtension == .m4a
                && $0.url.scheme == "https"
        }).max(by: { ($0.bitrate ?? 0) < ($1.bitrate ?? 0) }) else {
            throw DownloadError.service(String(localized: "No compatible audio track is available for this video."))
        }
        return audio.url
    }

    func resolve(videoID: String, quality: DownloadQuality, wifiOnly: Bool) async throws -> ResolvedMedia {
        if wifiOnly { try await Self.requireUnmeteredConnection() }
        try Task.checkCancellation()
        do {
            let streams = try await Self.streams(for: videoID)
            try Task.checkCancellation()
            let candidates = streams.map { stream in
                LocalMediaCandidate(
                    url: stream.url,
                    height: stream.videoResolution,
                    bitrate: stream.bitrate ?? 0,
                    hasVideo: stream.includesVideoTrack,
                    hasAudio: stream.includesAudioTrack,
                    compatible: (stream.fileExtension == .mp4 || stream.fileExtension == .m4a)
                        && (!stream.includesVideoTrack || stream.videoCodec == .avc1)
                        && (!stream.includesAudioTrack || stream.audioCodec == .mp4a)
                )
            }
            let selected = try Self.select(candidates, maxHeight: quality.maxHeight)
            let videoBytes = try await Self.contentLength(selected.url, wifiOnly: wifiOnly)
            var audioBytes: Int64?
            if let audio = selected.audioURL { audioBytes = try await Self.contentLength(audio, wifiOnly: wifiOnly) }
            return ResolvedMedia(url: selected.url, byteCount: videoBytes, audioURL: selected.audioURL,
                                 audioByteCount: audioBytes, usesByteRanges: true)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw DownloadError.service(String(localized: "On-device download couldn't resolve this video. \(error.localizedDescription) You can retry, update the app, or choose your server in Settings → Downloads."))
        }
    }

    /// Prefer the best picture under the ceiling, with audio always included. A progressive
    /// stream wins ties; otherwise AVFoundation joins the H.264 and AAC tracks without encoding.
    nonisolated static func select(_ candidates: [LocalMediaCandidate], maxHeight: Int) throws -> ResolvedMedia {
        let usable = candidates.filter { candidate in
            candidate.compatible && candidate.url.scheme == "https" && candidate.url.host != nil
        }
        let audio = usable.filter { $0.hasAudio && !$0.hasVideo }.max { $0.bitrate < $1.bitrate }
        let videos = usable.filter {
            $0.hasVideo && ($0.hasAudio || audio != nil) && ($0.height ?? 0) > 0
                && ($0.height ?? Int.max) <= maxHeight
        }.sorted {
            if $0.height != $1.height { return ($0.height ?? 0) > ($1.height ?? 0) }
            if $0.hasAudio != $1.hasAudio { return $0.hasAudio }
            return $0.bitrate > $1.bitrate
        }
        guard let video = videos.first else {
            throw DownloadError.service(String(localized: "No compatible video with audio is available at this quality. Try a higher quality or your server. Live and restricted videos may not be downloadable on this device."))
        }
        return ResolvedMedia(url: video.url, byteCount: nil, audioURL: video.hasAudio ? nil : audio?.url)
    }

    nonisolated static func progressivePlaybackURL(
        _ candidates: [LocalMediaCandidate], maxHeight: Int
    ) -> URL? {
        candidates.filter {
            $0.compatible && $0.hasVideo && $0.hasAudio
                && $0.url.scheme == "https" && $0.url.host != nil
                && ($0.height ?? 0) > 0 && ($0.height ?? Int.max) <= maxHeight
        }.sorted {
            if $0.height != $1.height { return ($0.height ?? 0) > ($1.height ?? 0) }
            return $0.bitrate > $1.bitrate
        }.first?.url
    }

    /// YouTube may accept bounded byte ranges while refusing an unbounded GET. Probe a single
    /// byte for the exact length, then hand bounded transfers to the background queue.
    private static func contentLength(_ url: URL, wifiOnly: Bool) async throws -> Int64 {
        var request = URLRequest(url: url)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        request.allowsCellularAccess = !wifiOnly
        request.allowsExpensiveNetworkAccess = !wifiOnly
        request.timeoutInterval = 30
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let response = response as? HTTPURLResponse else { throw DownloadError.noMedia }
        guard response.statusCode == 206 else { throw DownloadError.http(response.statusCode) }
        guard let range = MediaByteRange(header: response.value(forHTTPHeaderField: "Content-Range")),
              range.start == 0, range.end == 0 else {
            throw DownloadError.service(String(localized: "YouTube didn't provide the media length needed to download this video."))
        }
        return range.total
    }

    /// YouTubeKit's metadata requests use its own session. Gate extraction on the current path;
    /// the large media transfers additionally enforce the preference on every URLRequest.
    private static func requireUnmeteredConnection() async throws {
        let monitor = NWPathMonitor()
        let allowed = await withCheckedContinuation { continuation in
            monitor.pathUpdateHandler = { path in
                monitor.cancel()
                continuation.resume(returning: path.status == .satisfied && !path.isExpensive && !path.usesInterfaceType(.cellular))
            }
            monitor.start(queue: DispatchQueue(label: "com.atomtoto.BetterYouTube.download-network"))
        }
        try Task.checkCancellation()
        guard allowed else {
            throw DownloadError.service(String(localized: "Connect to Wi-Fi to download, or turn off Wi-Fi Only in Settings → Downloads."))
        }
    }
}

struct LocalMediaCandidate: Sendable {
    let url: URL
    let height: Int?
    let bitrate: Int
    let hasVideo: Bool
    let hasAudio: Bool
    let compatible: Bool
}

/// Runs only on completed local files. No FFmpeg, subprocess, or server is involved.
enum DownloadMediaAssembler {
    /// A downloaded track, timed by what it holds rather than by what its header claims.
    ///
    /// The two files YouTube hands out carry no duration of their own: an adaptive stream arrives
    /// as an init segment with an empty movie header followed by fragments, and nothing in it says
    /// how long the video is. Asked for a track's time range without being told to measure it,
    /// AVFoundation answers with an estimate worked out from the byte count, and on these streams
    /// that estimate lands around twice the truth. The guess is not harmless, because it is what
    /// decides how much is inserted into the composition: ask for twice the media that exists and
    /// AVFoundation keeps the request, inserting the real samples and leaving the rest of the range
    /// as an empty edit. The export then writes a file that plays its true length and holds a black
    /// screen for as long again — a video of double the duration with a blank tail. Precise timing
    /// makes the asset read the fragments before answering, so the ranges are the real ones.
    private static func measured(_ url: URL) -> AVURLAsset {
        AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
    }

    static func merge(video: URL, audio: URL, output: URL) async throws {
        let videoAsset = measured(video)
        let audioAsset = measured(audio)
        guard let videoTrack = try await videoAsset.loadTracks(withMediaType: .video).first,
              let audioTrack = try await audioAsset.loadTracks(withMediaType: .audio).first else {
            throw DownloadError.service(String(localized: "The downloaded files are missing a video or audio track."))
        }
        let composition = AVMutableComposition()
        guard let picture = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let sound = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw DownloadError.service(String(localized: "Couldn't prepare the downloaded video."))
        }
        let videoRange = try await videoTrack.load(.timeRange)
        let audioRange = try await audioTrack.load(.timeRange)
        let duration = CMTimeMinimum(videoRange.duration, audioRange.duration)
        guard duration.isNumeric, duration > .zero else { throw DownloadError.noMedia }
        try picture.insertTimeRange(CMTimeRange(start: videoRange.start, duration: duration), of: videoTrack, at: .zero)
        picture.preferredTransform = try await videoTrack.load(.preferredTransform)
        try sound.insertTimeRange(CMTimeRange(start: audioRange.start, duration: duration), of: audioTrack, at: .zero)
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw DownloadError.service(String(localized: "Couldn't assemble the downloaded video."))
        }
        // The composition is now as long as the media in it, and the export is told to end where
        // that does: a range never longer than the samples cannot turn into a gap at the end.
        export.timeRange = CMTimeRange(start: .zero, duration: duration)
        try Task.checkCancellation()
        // The async export follows the task: cancelling the download cancels the export with it.
        try await export.export(to: output, as: .mp4)
        try Task.checkCancellation()
        try await validate(output)
    }

    static func validate(_ url: URL) async throws {
        let asset = AVURLAsset(url: url)
        guard try await asset.load(.isPlayable),
              !(try await asset.loadTracks(withMediaType: .video)).isEmpty,
              !(try await asset.loadTracks(withMediaType: .audio)).isEmpty else {
            throw DownloadError.service(String(localized: "The download isn't a playable video with audio."))
        }
    }
}

/// Strict parsing prevents a truncated or ignored Range response from becoming a ready file.
struct MediaByteRange: Equatable {
    let start: Int64
    let end: Int64
    let total: Int64
    init?(header: String?) {
        guard let header, header.hasPrefix("bytes ") else { return nil }
        let parts = header.dropFirst(6).split(separator: "/")
        guard parts.count == 2, let total = Int64(parts[1]), total > 0 else { return nil }
        let bounds = parts[0].split(separator: "-")
        guard bounds.count == 2, let start = Int64(bounds[0]), let end = Int64(bounds[1]),
              start >= 0, end >= start, end < total else { return nil }
        self.start = start
        self.end = end
        self.total = total
    }
}
