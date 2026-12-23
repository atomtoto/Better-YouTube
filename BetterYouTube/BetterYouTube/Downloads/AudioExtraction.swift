import AVFoundation
import Foundation

/// Why a downloaded video's sound could not become a file of its own.
enum AudioExtractionError: LocalizedError, Equatable {
    /// The file has a picture but nothing to listen to.
    case noAudioTrack
    /// The sound is there but holds no time, so there is nothing to cut out of it.
    case emptyAudio
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .noAudioTrack:
            return String(localized: "This video has no sound to extract.")
        case .emptyAudio:
            return String(localized: "This video's sound is empty, so there is nothing to extract.")
        case .failed(let message):
            return message
        }
    }
}

/// The sound of a downloaded video, as a file of its own.
///
/// A download is one MP4 holding a picture and a sound, which is what the player wants and what
/// listening alone does not: an `.m4a` is a fraction of the size, opens in every music player, and
/// can be handed to another app without the video going with it.
///
/// The file is written beside the video, inside the download's own folder, so the Files app shows
/// the two together and removing the download removes both — nothing here needs cleaning up
/// separately.
enum DownloadedAudio {
    static let fileName = "audio.m4a"

    /// Where a download's extracted sound lives, whether or not it has been extracted yet.
    static func fileURL(for videoId: String) -> URL {
        DownloadStore.folder(for: videoId).appendingPathComponent(fileName)
    }

    /// The extracted file, if it is still on the device.
    ///
    /// Asked of the disk rather than of a record, because the folder is the user's too: a file
    /// deleted from the Files app is gone for the app as well, and a share sheet offering it would
    /// be offering nothing.
    static func existingFile(for videoId: String) -> URL? {
        let url = fileURL(for: videoId)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    static func remove(for videoId: String) {
        try? FileManager.default.removeItem(at: fileURL(for: videoId))
    }

    /// Writes the sound of `video` into `output` as AAC in an `.m4a`.
    ///
    /// The track is copied rather than re-encoded whenever the file already carries AAC, which is
    /// what every download in this app does: extraction is then a repackaging that takes a moment
    /// and loses nothing. A video whose sound is in a codec an `.m4a` cannot hold is converted
    /// instead of refused.
    ///
    /// The result appears in one step. The export lands in a temporary file beside the output and
    /// only takes its name once it has been read back and found to be the right audio, so a failed
    /// or interrupted extraction never leaves half a song where a share sheet could pick it up.
    static func extract(from video: URL, to output: URL) async throws {
        // Held until the export is over: a track only points back weakly at the asset it came from,
        // and a composition cut from a track whose asset is gone exports nothing at all.
        let source = measured(video)
        defer { withExtendedLifetime(source) {} }
        guard let track = try await source.loadTracks(withMediaType: .audio).first else {
            throw AudioExtractionError.noAudioTrack
        }
        let sound = try await track.load(.timeRange)
        guard sound.duration.isNumeric, sound.duration > .zero else {
            throw AudioExtractionError.emptyAudio
        }

        // A composition of the sound alone: exporting the video itself would keep a picture track
        // in the file, which is the one thing an audio-only export is for.
        let composition = AVMutableComposition()
        guard let copy = composition.addMutableTrack(
            withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw AudioExtractionError.failed(
                String(localized: "Couldn't prepare this video's sound for extraction.")
            )
        }
        try copy.insertTimeRange(
            CMTimeRange(start: sound.start, duration: sound.duration),
            of: track,
            at: .zero
        )

        let manager = FileManager.default
        let folder = output.deletingLastPathComponent()
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let temporary = folder.appendingPathComponent(".extracting-\(UUID().uuidString).m4a")
        defer { try? manager.removeItem(at: temporary) }

        do {
            try await write(composition, lasts: sound.duration, to: temporary,
                            preset: AVAssetExportPresetPassthrough)
        } catch {
            // Cancelling is not a codec problem, and retrying would export the whole thing again.
            try Task.checkCancellation()
            try await write(composition, lasts: sound.duration, to: temporary,
                            preset: AVAssetExportPresetAppleM4A)
        }

        try? manager.removeItem(at: output)
        try manager.moveItem(at: temporary, to: output)
    }

    /// Opened so that its time ranges are read from the fragments rather than estimated from the
    /// byte count, for the reason `DownloadMediaAssembler` measures: a stream's header can claim a
    /// duration it does not have, and an export told the wrong length writes that padding into the
    /// file as silence.
    private static func measured(_ url: URL) -> AVURLAsset {
        AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
    }

    /// Exports the composition as an `.m4a`, and reads it back before anyone else can.
    ///
    /// Passthrough is asked for first because copying AAC costs nothing and re-encoding costs
    /// quality; the preset that re-encodes is the answer to a sound in a codec an `.m4a` cannot
    /// carry, which is a failure of the passthrough rather than a property to be looked up.
    private static func write(
        _ composition: AVMutableComposition,
        lasts duration: CMTime,
        to output: URL,
        preset: String
    ) async throws {
        guard let export = AVAssetExportSession(asset: composition, presetName: preset) else {
            throw AudioExtractionError.failed(
                String(localized: "Couldn't extract this video's sound.")
            )
        }
        // An export refuses a file that is already there, and a passthrough that failed part-way
        // leaves one behind.
        try? FileManager.default.removeItem(at: output)
        // Every sample the composition holds, and not a moment more: a range longer than the media
        // becomes an empty edit, which exports as a file padded with silence.
        export.timeRange = CMTimeRange(start: .zero, duration: duration)
        // The index belongs at the front of a file about to be sent somewhere, so whatever gets it
        // can start playing before the last of it has arrived.
        export.shouldOptimizeForNetworkUse = true
        try Task.checkCancellation()
        // The async export follows the task, so cancelling the extraction cancels the export.
        try await export.export(to: output, as: .m4a)
        try Task.checkCancellation()
        try await verify(output, lasts: duration)
    }

    /// Reads back what was written: sound, no picture, and as long as the sound it was cut from.
    private static func verify(_ url: URL, lasts duration: CMTime) async throws {
        let asset = measured(url)
        guard try await asset.load(.isPlayable),
              let track = try await asset.loadTracks(withMediaType: .audio).first,
              try await asset.loadTracks(withMediaType: .video).isEmpty else {
            throw AudioExtractionError.failed(
                String(localized: "The extracted sound isn't readable.")
            )
        }
        let written = try await track.load(.timeRange).duration
        guard written.isNumeric, abs((written - duration).seconds) < 0.25 else {
            throw AudioExtractionError.failed(
                String(localized: "The extracted sound came out shorter than the video's.")
            )
        }
    }
}

/// What the app is extracting right now, and the failure worth showing.
///
/// Kept apart from `DownloadedAudio`, which is the work itself: a menu asks this whether to offer
/// an extraction or the finished file, and the extraction has to outlive the menu it was started
/// from — a long video is still being worked on after the menu has closed.
@MainActor
final class AudioExtraction: ObservableObject {
    static let shared = AudioExtraction()

    /// The videos being extracted, by id. A set because two downloads may be extracted at once,
    /// each in a folder of its own.
    @Published private(set) var extracting: Set<String> = []
    @Published var errorMessage: String?

    func isExtracting(_ videoId: String) -> Bool { extracting.contains(videoId) }

    /// Extracts a downloaded video's sound, off the menu's back and in a task of its own.
    func extract(_ videoId: String) {
        guard !extracting.contains(videoId) else { return }
        guard let media = DownloadStore.shared.readyMediaURL(for: videoId) else {
            errorMessage = String(localized: "This video is no longer on this device.")
            return
        }
        let output = DownloadedAudio.fileURL(for: videoId)
        extracting.insert(videoId)
        Task {
            do {
                try await DownloadedAudio.extract(from: media, to: output)
            } catch let failure as AudioExtractionError {
                self.errorMessage = failure.localizedDescription
            } catch {
                self.errorMessage = String(
                    localized: "The sound couldn't be extracted: \(error.localizedDescription)"
                )
            }
            self.extracting.remove(videoId)
            DownloadStore.shared.invalidateSize()
        }
    }

    /// Deletes a video's extracted sound, leaving the video where it is.
    func remove(_ videoId: String) {
        DownloadedAudio.remove(for: videoId)
        DownloadStore.shared.invalidateSize()
    }
}
