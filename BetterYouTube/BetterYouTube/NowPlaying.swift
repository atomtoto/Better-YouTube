import AVFoundation
import Foundation
import MediaPlayer
#if canImport(UIKit)
import UIKit
#endif
#if canImport(AppKit)
import AppKit
#endif

/// Keeps playback running when the app goes away, and puts it on the lock screen while it is.
///
/// Two halves. The audio session, claimed as `.playback`, is what lets iOS go on feeding the
/// player once the app is backgrounded or the screen locks — together with the `audio` entry in
/// `UIBackgroundModes`, without which the system stops the sound the moment the app leaves the
/// foreground. And the Now Playing centre, which is what makes that state legible: the title on
/// the lock screen, the artwork, the scrubber, and the buttons on headphones and in Control
/// Centre, all of which come back here to drive the same player the app's own transport does.
///
/// Only the first half is iOS's. macOS has no audio session to claim — an app that is open keeps
/// its sound — but it has the same Now Playing centre, which is what fills the media widget in
/// Control Centre and answers the keyboard's play/pause key. So the second half runs on both, and
/// with one addition: macOS wants the play state said outright, where iOS reads it off the rate.
///
/// The video itself keeps playing in YouTube's embed, ads and view count included. What changes
/// is only that the app stops throwing playback away when it loses the screen.
@MainActor
final class NowPlaying {
    static let shared = NowPlaying()

    private var hasWiredCommands = false
    #if os(iOS)
    private var isSessionActive = false
    /// The session is mixing with other sound, as it starts from the background: until it takes
    /// the sound back for itself, the lock screen and headphones don't drive it.
    private(set) var isMixing = false
    #endif
    /// The artwork already fetched, so a pause and a resume don't re-download it.
    private var artworkVideoId: String?
    private var artwork: MPMediaItemArtwork?
    private var artworkTask: Task<Void, Never>?

    private init() {}

    /// Claims the audio session. Called when a video starts, not at launch: until something is
    /// playing there is no reason to interrupt whatever else the phone is doing.
    ///
    /// Claimed again every time rather than once: the embed plays through WebKit, whose playback
    /// takes the sound from the app's session while it lasts. Answers whether the session is
    /// the app's now — from the background, iOS refuses it while WebKit still holds the sound.
    ///
    /// `mixing`, the session plays alongside other sound instead of taking it over — the one kind
    /// iOS lets an app start from the background once WebKit has had the sound. See
    /// `isMixing`.
    @discardableResult
    func begin(mixing: Bool = false) -> Bool {
        wireCommandsIfNeeded()
        #if os(iOS)
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback, options: mixing ? [.mixWithOthers] : [])
            try session.setActive(true)
            isSessionActive = true
            isMixing = mixing
            return true
        } catch {
            // Nothing to do but carry on: playback still works in the foreground, and saying so
            // in the UI would be noise about a thing the listener can't act on. A session already
            // going stays as it was.
            return false
        }
        #else
        return true
        #endif
    }

    /// Hands the audio session back when playback stops for good.
    func end() {
        let commands = MPRemoteCommandCenter.shared()
        commands.playCommand.isEnabled = false
        commands.pauseCommand.isEnabled = false
        commands.togglePlayPauseCommand.isEnabled = false
        commands.nextTrackCommand.isEnabled = false
        commands.previousTrackCommand.isEnabled = false
        artworkTask?.cancel()
        artworkVideoId = nil
        artwork = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        #if os(macOS)
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        #endif

        #if os(iOS)
        guard isSessionActive else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        isSessionActive = false
        #endif
    }

    /// Publishes what is playing. Called when the video, the play state, the duration or the
    /// position *jumps* — never on the position ticking, which the system extrapolates from the
    /// playback rate on its own.
    func update(video: Video?, isPlaying: Bool, elapsed: Double, duration: Double,
                rate: Double = 1, audioOnly: Bool = false, hasNext: Bool = false,
                hasPrevious: Bool = false) {
        let commands = MPRemoteCommandCenter.shared()
        commands.playCommand.isEnabled = video != nil
        commands.pauseCommand.isEnabled = video != nil
        commands.togglePlayPauseCommand.isEnabled = video != nil
        commands.nextTrackCommand.isEnabled = hasNext
        commands.previousTrackCommand.isEnabled = hasPrevious
        // Settings → Playback, the same lengths as the player's own skip buttons.
        commands.skipForwardCommand.preferredIntervals = [NSNumber(value: SkipIntervalPreference.forward)]
        commands.skipBackwardCommand.preferredIntervals = [NSNumber(value: SkipIntervalPreference.back)]
        guard let video else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            #if os(macOS)
            MPNowPlayingInfoCenter.default().playbackState = .stopped
            #endif
            return
        }

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: video.title,
            MPMediaItemPropertyArtist: video.channelTitle,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            // The speed chosen in the player, so the lock screen's scrubber keeps up with it.
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? rate : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: rate,
            MPNowPlayingInfoPropertyIsLiveStream: false,
            MPNowPlayingInfoPropertyMediaType: audioOnly
                ? MPNowPlayingInfoMediaType.audio.rawValue : MPNowPlayingInfoMediaType.video.rawValue
        ]
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        if let artwork, artworkVideoId == video.id {
            info[MPMediaItemPropertyArtwork] = artwork
        }

        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        #if os(macOS)
        // iOS infers this from the playback rate above; macOS shows nothing at all in Control
        // Centre until it is told, so it is said here as well.
        MPNowPlayingInfoCenter.default().playbackState = isPlaying ? .playing : .paused
        #endif
        loadArtworkIfNeeded(for: video)
    }

    // MARK: - Artwork

    private func loadArtworkIfNeeded(for video: Video) {
        guard artworkVideoId != video.id, let url = video.thumbnailURL else { return }
        artworkVideoId = video.id
        artwork = nil

        artworkTask?.cancel()
        artworkTask = Task { [weak self] in
            guard let (data, _) = try? await URLSession.shared.data(from: url),
                  let image = PlatformImage(data: data),
                  !Task.isCancelled,
                  let self,
                  self.artworkVideoId == video.id else { return }

            let artwork = Self.makeArtwork(image)
            self.artwork = artwork
            // Slot it into what is already published rather than rebuilding the lot: the
            // position in there is newer than anything this task knows.
            MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] = artwork
        }
    }

    /// MediaPlayer asks for the picture from a queue of its own, so the closure that answers
    /// can't belong to the main actor — Swift 6 checks, and a main-actor closure called there
    /// stops the app. Made out here, nonisolated, it belongs to no one.
    nonisolated private static func makeArtwork(_ image: PlatformImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    // MARK: - The lock screen's buttons

    private func wireCommandsIfNeeded() {
        guard !hasWiredCommands else { return }
        hasWiredCommands = true

        let commands = MPRemoteCommandCenter.shared()

        // These arrive on the main thread but through a closure that carries no isolation of its
        // own, so each one says as much rather than hopping — a lock-screen button that answered
        // an actor hop later would have missed its moment.
        commands.playCommand.addTarget { _ in
            MainActor.assumeIsolated {
                PlayerManager.shared.resume()
                return .success
            }
        }
        commands.pauseCommand.addTarget { _ in
            MainActor.assumeIsolated {
                PlayerManager.shared.pause()
                return .success
            }
        }
        commands.togglePlayPauseCommand.addTarget { _ in
            MainActor.assumeIsolated {
                PlayerManager.shared.togglePlayPause()
                return .success
            }
        }
        commands.nextTrackCommand.addTarget { _ in
            MainActor.assumeIsolated {
                let player = PlayerManager.shared
                guard !player.upNext.isEmpty else { return MPRemoteCommandHandlerStatus.noSuchContent }
                player.playNext()
                return MPRemoteCommandHandlerStatus.success
            }
        }
        commands.previousTrackCommand.addTarget { _ in
            MainActor.assumeIsolated {
                let player = PlayerManager.shared
                guard player.hasPrevious else { return MPRemoteCommandHandlerStatus.noSuchContent }
                player.playPrevious()
                return MPRemoteCommandHandlerStatus.success
            }
        }
        commands.changePlaybackPositionCommand.addTarget { event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            return MainActor.assumeIsolated {
                PlayerManager.shared.seek(to: event.positionTime)
                return .success
            }
        }
        commands.skipForwardCommand.addTarget { event in
            guard let event = event as? MPSkipIntervalCommandEvent else { return .commandFailed }
            return MainActor.assumeIsolated {
                let player = PlayerManager.shared
                player.seek(to: player.progress.currentTime + event.interval)
                return .success
            }
        }
        commands.skipBackwardCommand.addTarget { event in
            guard let event = event as? MPSkipIntervalCommandEvent else { return .commandFailed }
            return MainActor.assumeIsolated {
                let player = PlayerManager.shared
                player.seek(to: player.progress.currentTime - event.interval)
                return .success
            }
        }
    }
}
