import Foundation
import Testing
#if os(iOS)
import AVFoundation
import UIKit
#endif
@testable import BetterYouTube

@MainActor
struct PlaybackOptionsTests {
    @Test("A description's timestamp list becomes chapters")
    func descriptionChapters() {
        let description = """
        Microplastics are accumulating in human brains.
        https://www.youtube.com/watch?v=0PT5c1z3LL8

        00:00 Intro
        0:05 - The cool thing
        [1:02:17] Ending: the end
        """
        let chapters = DescriptionChapters.parse(description)
        #expect(chapters.map(\.title) == ["Intro", "The cool thing", "Ending: the end"])
        #expect(chapters.map(\.start) == [0, 5, 3737])
    }

    @Test("Lists that don't start at 0:00, are too short or go backwards aren't chapters")
    func notChapters() {
        #expect(DescriptionChapters.parse("1:00 One\n2:00 Two\n3:00 Three").isEmpty)
        #expect(DescriptionChapters.parse("0:00 One\n2:00 Two").isEmpty)
        // A second list further down ends the first one rather than joining it.
        let chapters = DescriptionChapters.parse("0:00 A\n1:00 B\n2:00 C\n\nTracklist\n0:30 Song")
        #expect(chapters.map(\.title) == ["A", "B", "C"])
        // A timestamp inside a sentence is a link, not a chapter.
        #expect(DescriptionChapters.parse("See 0:00 here\nand 1:00 there\nor 2:00 after").isEmpty)
    }

    @Test("The embed's report fills the menus, and an ad or the end lets YouTube's layer through")
    func embedReport() throws {
        let json = """
        {"qualities":[{"id":"hd1080","title":"1080p"},{"id":"hd720","title":"720p"}],
         "quality":"auto","qualityLabel":"720p",
         "captions":[{"id":".en","title":"English"},{"id":"a.fr","title":"French (auto-generated)"}],
         "caption":".en","translation":"it","translations":[{"id":"it","title":"Italian"}],
         "audioTracks":[{"id":"en-US.4","title":"English original"},{"id":"fr.3","title":"French"}],
         "audioTrack":"fr.3","rates":[0.5,1,2],"rate":1.5,
         "chapters":[{"title":"Intro","start":0},{"title":"Red Light","start":61.5}],
         "ad":false,"ended":false}
        """
        let report = try JSONDecoder().decode(EmbedOptionsReport.self, from: Data(json.utf8))
        let options = PlaybackOptions()
        options.apply(report)
        #expect(options.qualities.map(\.title) == ["1080p", "720p"])
        #expect(options.quality == PlaybackOptions.automaticQuality)
        #expect(options.playingQualityLabel == "720p")
        #expect(options.caption == ".en")
        #expect(options.translation == "it")
        #expect(options.audioTrack == "fr.3")
        #expect(options.rate == 1.5)
        #expect(options.chapter(at: 90)?.title == "Red Light")
        #expect(options.chapter(at: 10)?.title == "Intro")
        #expect(!options.showsYouTubeLayer)

        let ad = try JSONDecoder().decode(EmbedOptionsReport.self, from: Data(#"{"ad":true}"#.utf8))
        options.apply(ad)
        #expect(options.showsYouTubeLayer)
        // A report without chapters keeps the ones already known, from the description.
        #expect(options.chapters.count == 2)
    }

    @Test("Highest asks for the best quality on offer, 4K included; Auto asks for nothing")
    func qualityPreference() {
        let qualities = [
            PlaybackChoice(id: "hd2160", title: "2160p"),
            PlaybackChoice(id: "hd1080", title: "1080p"),
            PlaybackChoice(id: "hd720", title: "720p"),
        ]
        #expect(VideoQualityPreference.highest.quality(among: qualities) == "hd2160")
        #expect(VideoQualityPreference.highest.quality(among: []) == nil)
        #expect(VideoQualityPreference.automatic.quality(among: qualities) == nil)
    }

    @Test("Holding to speed up doesn't let the embed's reported speed replace the chosen one")
    func speedingUpKeepsChosenRate() throws {
        let options = PlaybackOptions()
        options.reset(rate: 1.25)
        options.setSpeedingUp(true)
        let report = try JSONDecoder().decode(EmbedOptionsReport.self, from: Data(#"{"rate":2}"#.utf8))
        options.apply(report)
        #expect(options.rate == 1.25)
        options.setSpeedingUp(false)
        #expect(options.rate == 1.25)
    }

    @Test("The player chosen in Settings applies as far as it can")
    func chosenControls() {
        // YouTube's controls can't play a downloaded file, which keeps the app's.
        #expect(PlayerManager.controls(chosen: .youTube, isFullScreen: false, isLocal: false) == .youTube)
        #expect(PlayerManager.controls(chosen: .youTube, isFullScreen: false, isLocal: true) == .app)
        #if os(iOS)
        // Full screen is the Full-Screen Player's to decide.
        #expect(PlayerManager.controls(chosen: .youTube, isFullScreen: true, isLocal: false) == .app)
        #else
        // A Mac keeps the choice full screen too, and macOS's player takes downloads as well.
        #expect(PlayerManager.controls(chosen: .youTube, isFullScreen: true, isLocal: false) == .youTube)
        #expect(PlayerManager.controls(chosen: .system, isFullScreen: true, isLocal: true) == .system)
        #endif
    }

    @Test("Docking a full-screen video takes it out of full screen, and turning the phone back leaves it docked")
    func dockingLeavesFullScreen() {
        let player = PlayerManager(resolveAudio: { _ in throw CancellationError() }, downloadedMediaURL: { _ in nil })
        defer { player.close() }
        player.setLandscape(true)
        player.play(Video(id: "full-screen-test", title: "Video", channelId: "channel", channelTitle: "Channel",
                          description: "", thumbnailURL: nil, publishedAt: nil))
        #expect(player.isFullScreen)

        player.collapse()
        #expect(!player.isExpanded)
        #expect(!player.isFullScreen)

        // Open again, it has the screen to itself, as any video does on a phone on its side.
        player.expand()
        #expect(player.isFullScreen)

        player.collapse()
        player.setLandscape(false)
        #expect(!player.isExpanded)
    }

    @Test("A player this platform doesn't have falls back to the app's")
    func unavailableControls() {
        let key = PlayerControlsPreference.storageKey
        defer { UserDefaults.standard.removeObject(forKey: key) }
        UserDefaults.standard.removeObject(forKey: key)
        #expect(PlayerControlsPreference.stored == .app)
        UserDefaults.standard.set(PlayerControlsPreference.system.rawValue, forKey: key)
        #if os(iOS)
        #expect(PlayerControlsPreference.stored == .app)
        #else
        #expect(PlayerControlsPreference.stored == .system)
        #endif
    }
}

struct StreamIndexTests {
    private let url = URL(string: "https://example.com/videoplayback?itag=140")!

    /// A header, then an index of two pieces: 5 s in 100 bytes, then 4.5 s in 200.
    private var stream: [UInt8] {
        func box(_ type: String, _ body: [UInt8]) -> [UInt8] {
            be(UInt64(8 + body.count), 4) + Array(type.utf8) + body
        }
        func be(_ value: UInt64, _ count: Int) -> [UInt8] {
            (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * UInt64(count - 1 - $0))) }
        }
        let sidx = box("sidx", [0, 0, 0, 0] + be(1, 4) + be(1000, 4) + be(0, 4) + be(0, 4) + be(0, 2) + be(2, 2)
            + be(100, 4) + be(5000, 4) + be(0x9000_0000, 4)
            + be(200, 4) + be(4500, 4) + be(0x9000_0000, 4))
        return box("ftyp", Array(repeating: 0, count: 8)) + box("moov", Array(repeating: 0, count: 8)) + sidx
    }

    @Test("A stream's index gives where each of its pieces lies")
    func readsIndex() throws {
        guard case .index(let index) = StreamIndex.parse(Data(stream), url: url) else {
            Issue.record("No index read")
            return
        }
        #expect(index.headerLength == 32)
        // The pieces start right after the index, which ends at byte 88.
        #expect(index.segments == [
            StreamIndex.Segment(offset: 88, length: 100, duration: 5),
            StreamIndex.Segment(offset: 188, length: 200, duration: 4.5),
        ])
        let playlist = index.playlist
        #expect(playlist.contains("#EXT-X-TARGETDURATION:5\n"))
        #expect(playlist.contains("#EXT-X-MAP:URI=\"\(url.absoluteString)\",BYTERANGE=\"32@0\""))
        #expect(playlist.contains("#EXTINF:4.500,\n#EXT-X-BYTERANGE:200@188\n\(url.absoluteString)\n"))
        #expect(playlist.hasSuffix("#EXT-X-ENDLIST\n"))
    }

    @Test("An index running past what was read asks for more, and a stream without one has none")
    func incompleteOrMissingIndex() {
        #expect(StreamIndex.parse(Data(stream.prefix(60)), url: url) == .needs(88))
        let noIndex: [UInt8] = [0, 0, 0, 8] + Array("moof".utf8)
        #expect(StreamIndex.parse(Data(noIndex), url: url) == .invalid)
    }

    @Test("A size too large to be one is refused rather than counted with")
    func impossibleSize() {
        let long: [UInt8] = [0, 0, 0, 1] + Array("moov".utf8)
        let beyondSigned = long + Array(repeating: 0xFF, count: 8)
        #expect(StreamIndex.parse(Data(beyondSigned), url: url) == .invalid)
        let overflowing: [UInt8] = Array(stream[..<16]) + long + [0x7F] + Array(repeating: 0xFF, count: 7)
        #expect(StreamIndex.parse(Data(overflowing), url: url) == .invalid)
    }
}

#if os(iOS)
@Suite(.serialized)
@MainActor
struct BackgroundPlaybackTests {
    @Test("Leaving the app moves a streamed video's sound to the native player, and returning gives it back to the embed")
    func handoffAndReturn() async throws {
        UserDefaults.standard.removeObject(forKey: BackgroundPlaybackPreference.storageKey)
        let audio = try silence()
        let player = PlayerManager(resolveAudio: { _ in audio }, downloadedMediaURL: { _ in nil })
        defer {
            NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            player.close()
        }
        player.play(video())
        // The embed would report itself playing; there is no web view here to do it.
        player.resume()
        #expect(player.source == .embed)

        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        try await waitUntil { player.source == .local(audio) && player.isPlaying }

        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        #expect(player.source == .embed)
        #expect(player.isPlaying)
        // The native player carries the sound until the embed plays again; a pause ends that.
        #expect(player.local.player.currentItem != nil)
        player.pause()
        #expect(player.local.player.currentItem == nil)
    }

    @Test("Coming back before the sound has started goes on playing, unless it was paused", arguments: [false, true])
    func returnBeforeTheSoundStarts(isPaused: Bool) async throws {
        UserDefaults.standard.removeObject(forKey: BackgroundPlaybackPreference.storageKey)
        let audio = try silence()
        let player = PlayerManager(resolveAudio: { _ in audio }, downloadedMediaURL: { _ in nil })
        defer {
            NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            player.close()
        }
        player.play(video())
        player.resume()
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        try await waitUntil { player.source == .local(audio) }
        if isPaused { player.pause() }

        // What the native player reports while it waits for the first piece of a stream.
        player.local.onPlayingChanged?(!isPaused)
        player.local.onBufferingChanged?(true)
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        #expect(player.source == .embed)
        #expect(player.isPlaying == !isPaused)
    }

    @Test("A Picture in Picture window the lock closes hands the sound to the native player")
    func pictureInPictureClosedWhileAway() async throws {
        UserDefaults.standard.removeObject(forKey: BackgroundPlaybackPreference.storageKey)
        let audio = try silence()
        let player = PlayerManager(resolveAudio: { _ in audio }, downloadedMediaURL: { _ in nil })
        defer {
            NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            player.close()
        }
        player.play(video())
        player.resume()
        try await Task.sleep(for: .milliseconds(100))

        // In its window, the video goes on by itself.
        player.embedPictureInPictureDidChange(true)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        #expect(player.source == .embed)

        // The lock closes the window: the sound carries on alone.
        player.embedPictureInPictureDidChange(false)
        try await waitUntil { player.source == .local(audio) && player.isPlaying }
    }

    @Test("With Background Playback off, leaving the app pauses instead")
    func pausesWhenTurnedOff() {
        UserDefaults.standard.set(false, forKey: BackgroundPlaybackPreference.storageKey)
        let player = PlayerManager(resolveAudio: { _ in
            Issue.record("Nothing should be resolved for the background when it is off")
            throw CancellationError()
        }, downloadedMediaURL: { _ in nil })
        defer {
            NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            UserDefaults.standard.removeObject(forKey: BackgroundPlaybackPreference.storageKey)
            player.close()
        }
        player.play(video())
        player.resume()

        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        #expect(!player.isPlaying)
        #expect(player.source == .embed)
    }

    /// A minute without a sound. The one-second fixture could be over, on a busy machine, before
    /// a test got to see that it was playing.
    private func silence() throws -> URL {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        let minute = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 60 * 8_000))
        minute.frameLength = minute.frameCapacity
        minute.floatChannelData?[0].update(repeating: 0, count: Int(minute.frameLength))
        let url = FileManager.default.temporaryDirectory.appending(path: "silence.caf")
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: minute)
        return url
    }

    private func video() -> Video {
        Video(id: "background-test-\(UUID().uuidString)", title: "Video", channelId: "channel",
              channelTitle: "Channel", description: "", thumbnailURL: nil, publishedAt: nil)
    }

    @Test("A sound that can't be resolved says so, rather than going quiet at the lock")
    func unresolvableSoundIsReported() async throws {
        UserDefaults.standard.removeObject(forKey: BackgroundPlaybackPreference.storageKey)
        let player = PlayerManager(resolveAudio: { _ in
            throw URLError(.timedOut)
        }, downloadedMediaURL: { _ in nil })
        defer { player.close() }

        player.play(video())

        // It happens while the video plays, with the screen still on: the app can only say it
        // afterwards, and saying nothing is what made this look like a lock screen problem.
        try await waitUntil { player.backgroundPlaybackIssue != nil }
        #expect(player.source == .embed)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("Timed out")
    }
}
#endif

/// The lock screen's transport: what is playing, and what the buttons either side of it reach.
/// Next is the queue; previous is the videos played before, kept here rather than in it.
@Suite(.serialized)
@MainActor
struct PlaybackHistoryTests {
    @Test("Previous goes back to the video played before, and next comes back to the one it left")
    func previousAndNext() {
        let player = silentPlayer()
        defer { player.close() }
        let first = video("first"), second = video("second")

        player.play(first)
        #expect(!player.hasPrevious)
        player.play(second)
        #expect(player.hasPrevious)

        player.playPrevious()
        #expect(player.currentVideo?.id == first.id)
        #expect(!player.hasPrevious)
        // The one it left joins the queue in front of what was already there, so next is a
        // step back to where it was.
        #expect(player.upNext.map(\.id) == [second.id])

        player.playNext()
        #expect(player.currentVideo?.id == second.id)
    }

    @Test("Walking back twice doesn't bounce between the last two videos")
    func previousTwice() {
        let player = silentPlayer()
        defer { player.close() }
        let first = video("first"), second = video("second"), third = video("third")
        player.play(first)
        player.play(second)
        player.play(third)

        player.playPrevious()
        #expect(player.currentVideo?.id == second.id)
        #expect(player.hasPrevious)

        player.playPrevious()
        #expect(player.currentVideo?.id == first.id)
        #expect(!player.hasPrevious)
        // Nothing played before the first one, so the button has nothing left to do.
        player.playPrevious()
        #expect(player.currentVideo?.id == first.id)
    }

    @Test("Replaying a video, and closing the player, leave nothing behind")
    func replayAndClose() {
        let player = silentPlayer()
        defer { player.close() }
        let only = video("only"), next = video("next")
        player.play(only)
        player.play(only)
        #expect(!player.hasPrevious)

        player.play(next)
        #expect(player.hasPrevious)
        player.close()
        #expect(!player.hasPrevious)
        #expect(player.currentVideo == nil)
    }

    /// A player with nothing to play: these only look at what it is asked to play and the order
    /// it remembers, never at sound.
    private func silentPlayer() -> PlayerManager {
        PlayerManager(resolveAudio: { _ in
            throw CancellationError()
        }, downloadedMediaURL: { _ in nil })
    }

    private func video(_ id: String) -> Video {
        Video(id: "history-test-\(id)", title: id, channelId: "channel", channelTitle: "Channel",
              description: "", thumbnailURL: nil, publishedAt: nil)
    }
}

/// The two sorts: the account's playlists, and what a playlist holds.
struct PlaylistSortTests {
    @Test("A playlist keeps its own order unless another is asked for, which dates or views decide")
    func playlistVideos() {
        let newest = video("newest", published: 300, views: 5)
        let middle = video("middle", published: 200, views: 50)
        // No date and no view count to speak of: last, either way.
        let unknown = video("unknown")
        let list = [newest, middle, unknown]

        #expect(PlaylistVideosSortOrder.playlist.sorted(list) == list)
        #expect(PlaylistVideosSortOrder.newest.sorted(list) == [newest, middle, unknown])
        #expect(PlaylistVideosSortOrder.oldest.sorted(list) == [middle, newest, unknown])
        #expect(PlaylistVideosSortOrder.mostViewed.sorted(list) == [middle, newest, unknown])
    }

    @Test("Read backwards, the playlist's own order is the same list the other way round")
    func playlistVideosReversed() {
        let first = video("first", published: 100)
        let second = video("second", published: 300)
        let third = video("third")
        let list = [first, second, third]

        #expect(PlaylistVideosSortOrder.reversed.sorted(list) == [third, second, first])
        // A list of one, or of none, reads the same either way.
        #expect(PlaylistVideosSortOrder.reversed.sorted([second]) == [second])
        #expect(PlaylistVideosSortOrder.reversed.sorted([]).isEmpty)
    }

    @Test("As much to go on as another video leaves the two in the playlist's own order")
    func tiesKeepTheListAsItWas() {
        let first = video("first", title: "Same", published: 100, views: 10)
        let second = video("second", title: "Same", published: 100, views: 10)
        #expect(PlaylistVideosSortOrder.mostViewed.sorted([first, second]) == [first, second])
        #expect(PlaylistVideosSortOrder.mostViewed.sorted([second, first]) == [second, first])
        #expect(PlaylistVideosSortOrder.title.sorted([first, second]) == [first, second])
        #expect(PlaylistVideosSortOrder.newest.sorted([second, first]) == [second, first])
    }

    @Test("A title sorts the way the system sorts names, whatever the capitals")
    func titles() {
        let beta = video("beta", title: "Beta")
        let alpha = video("alpha", title: "alpha")
        let gamma = video("gamma", title: "Gamma")
        #expect(PlaylistVideosSortOrder.title.sorted([beta, alpha, gamma]) == [alpha, beta, gamma])
    }

    @Test("The account's playlists sort by name or by how many videos they hold, and its own order is untouched")
    func playlists() {
        let big = playlist("big", "Zed", 40)
        let small = playlist("small", "alpha", 2)
        // The count the account gave is a count, not a promise: a playlist without one goes last.
        let unknown = playlist("unknown", "Mid", nil)
        let list = [big, small, unknown]

        #expect(PlaylistsSortOrder.account.sorted(list) == list)
        #expect(PlaylistsSortOrder.title.sorted(list) == [small, unknown, big])
        #expect(PlaylistsSortOrder.videos.sorted(list) == [big, small, unknown])
    }

    private func video(_ id: String, title: String? = nil, published: TimeInterval? = nil,
                       views: Int? = nil) -> Video {
        var video = Video(
            id: id, title: title ?? id, channelId: "channel", channelTitle: "Channel",
            description: "", thumbnailURL: nil,
            publishedAt: published.map { Date(timeIntervalSince1970: $0) }
        )
        video.viewCount = views
        return video
    }

    private func playlist(_ id: String, _ title: String, _ count: Int?) -> Playlist {
        Playlist(id: id, title: title, description: "", thumbnailURL: nil, itemCount: count)
    }
}
