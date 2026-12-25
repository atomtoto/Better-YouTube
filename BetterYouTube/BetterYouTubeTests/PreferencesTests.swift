import Foundation
import Testing
@testable import BetterYouTube

@MainActor
struct PreferencesTests {
    /// What `UserDefaults` holds on devices in the field today, written out rather than derived
    /// from the raw values themselves — otherwise this would only ever agree with itself.
    ///
    /// A renamed raw value is a setting silently lost: the app reads the new name, finds nothing,
    /// falls back to its default, and leaves the old value on disk. Failing here is the only
    /// warning anyone gets.
    private static let spellings: [Preferences.Key: String] = [
        .settingsTab: "show_settings_tab",
        .searchTab: "search_in_tab_bar",
        .launchSection: "launch_section",
        .tabBarList: "tab_bar_list",
        .warmBackground: "warm_background",
        .miniPlayerStyle: "mini_player_style",
        .floatingMiniPlayerSize: "floating_mini_player_size",
        .playerControls: "player_controls",
        .fullScreenPlayer: "full_screen_player",
        .fullScreenControlsPlacement: "full_screen_controls_placement",
        .holdToSpeedUp: "hold_to_speed_up",
        .backgroundPlayback: "background_playback",
        .autoPictureInPicture: "auto_picture_in_picture",
        .skipBackSeconds: "skip_back_seconds",
        .skipForwardSeconds: "skip_forward_seconds",
        .autoplayNextVideo: "autoplay_next_video",
        .iPadPlayerControls: "ipad_mac_player_controls",
        .videoQuality: "video_quality",
        .playlistsSortOrder: "playlists_sort_order",
        .playlistVideosSortOrder: "playlist_videos_sort_order",
        .searchYouTubeSuggestions: "search_youtube_suggestions",
        .downloadQuality: "download_quality",
        .downloadWifiOnly: "download_wifi_only",
        .downloadStorageLimit: "download_storage_limit_gb",
        .autoImportYouTubeNotifications: "auto_import_youtube_notifications",
        .onboardingStarted: "onboarding_started",
        .onboardingCompleted: "onboarding_completed",
    ]

    /// Adding a case without adding it here fails, which is the point: the new setting gets a
    /// spelling nobody can change afterwards by accident.
    @Test("every preference keeps the spelling it already has")
    func spellingsAreStable() {
        let declared: [Preferences.Key: String] = Dictionary(
            uniqueKeysWithValues: Preferences.Key.allCases.map { ($0, $0.rawValue) }
        )
        #expect(declared == Self.spellings)
    }

    @Test("reset erases every preference the app knows about")
    func resetsEveryPreference() throws {
        let suite = "PreferencesTests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }

        for key in Preferences.allKeys {
            store.set(true, forKey: key)
        }
        let written = Preferences.allKeys.filter { store.object(forKey: $0) != nil }
        #expect(written.count == Preferences.allKeys.count)

        AppReset.erasePreferences(in: store)

        let left = Preferences.allKeys.filter { store.object(forKey: $0) != nil }
        #expect(left.isEmpty)
    }
}
