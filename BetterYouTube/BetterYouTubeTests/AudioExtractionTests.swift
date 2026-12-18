import AVFoundation
import Foundation
import Testing
@testable import BetterYouTube

struct AudioExtractionTests {
    /// A download is one file holding a picture and a sound. What comes out is the sound alone,
    /// with no picture left in it and as long as the video it came from.
    @Test func extractsTheSoundOnItsOwn() async throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let movie = try await muxedFixture(in: folder)
        let output = folder.appendingPathComponent("audio.m4a")

        try await DownloadedAudio.extract(from: movie, to: output)

        let asset = AVURLAsset(url: output)
        #expect(try await asset.load(.isPlayable))
        #expect(try await asset.loadTracks(withMediaType: .video).isEmpty)

        let sound = try await asset.loadTracks(withMediaType: .audio)
        #expect(sound.count == 1)
        let track = try #require(sound.first)
        let seconds = try await track.load(.timeRange).duration.seconds
        let movieSeconds = try await AVURLAsset(url: movie).load(.duration).seconds
        #expect(
            abs(seconds - movieSeconds) < 0.25,
            "extracted \(seconds)s from a \(movieSeconds)s video"
        )
    }

    /// A video with no sound says so, and leaves nothing behind for a share sheet to offer.
    @Test func refusesAVideoWithNoSound() async throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let output = folder.appendingPathComponent("audio.m4a")

        await #expect(throws: AudioExtractionError.noAudioTrack) {
            try await DownloadedAudio.extract(from: mediaFixture("video.mp4"), to: output)
        }
        #expect(!FileManager.default.fileExists(atPath: output.path))
        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(left.isEmpty, "left \(left) behind")
    }

    /// Extracting over an older file replaces it in one step: an interrupted export can never be
    /// mistaken for a finished one, because the file only appears once it has been read back.
    @Test func replacesAnEarlierFile() async throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let movie = try await muxedFixture(in: folder)
        let output = folder.appendingPathComponent("audio.m4a")
        try Data("not a sound".utf8).write(to: output)

        try await DownloadedAudio.extract(from: movie, to: output)

        let asset = AVURLAsset(url: output)
        #expect(try await asset.load(.isPlayable))
        let sound = try await asset.loadTracks(withMediaType: .audio)
        #expect(sound.count == 1)
        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(left.sorted() == ["audio.m4a", "video.mp4"], "found \(left)")
    }

    /// Beside the video, in the download's own folder, so removing the download takes both.
    @Test func keepsTheFileBesideTheVideo() {
        let url = DownloadedAudio.fileURL(for: "dQw4w9WgXcQ")
        #expect(url.lastPathComponent == "audio.m4a")
        #expect(url.deletingLastPathComponent().lastPathComponent == "dQw4w9WgXcQ")
    }
}

private func temporaryFolder() -> URL {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("audio-extraction-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

/// The file a download is: the video and the sound fixtures joined the way the app joins them.
private func muxedFixture(in folder: URL) async throws -> URL {
    let movie = folder.appendingPathComponent("video.mp4")
    try await DownloadMediaAssembler.merge(
        video: mediaFixture("video.mp4"),
        audio: mediaFixture("audio.m4a"),
        output: movie
    )
    return movie
}

private func mediaFixture(_ name: String) -> URL {
    let bundle = Bundle(for: AudioFixtureBundle.self)
    return bundle.url(forResource: name, withExtension: nil, subdirectory: "Fixtures")!
}
private final class AudioFixtureBundle: NSObject {}
