import Foundation

/// Every setting the app keeps in `UserDefaults`, in one list.
///
/// Two places need the same answer to "what are this app's preferences?": the type that reads one,
/// and `AppReset`, which has to erase all of them. Written out at both ends, the second answer
/// drifts — a setting added to a type nobody remembered to add to `AppReset` survives the erase,
/// and nothing says so. So the keys are declared here once, `AppReset` walks `allCases`, and a
/// setting added below is erased with the rest without anyone having to remember it.
///
/// The spelling is what `UserDefaults` already holds on every device in the field, so renaming a
/// raw value loses that setting: the app reads the new name, finds nothing, and falls back to its
/// default with the old value still on disk. `PreferencesTests` pins each one for that reason.
///
/// The two credentials — the API key and the OAuth client ID — are deliberately absent. Their
/// stores hold them in memory as well, so they are cleared through those stores, which is what
/// keeps the running app and the defaults saying the same thing.
enum Preferences {
    enum Key: String, CaseIterable, Sendable {
        // Where the app opens, and what its bars show.
        case settingsTab = "show_settings_tab"
        case searchTab = "search_in_tab_bar"
        case launchSection = "launch_section"
        case tabBarList = "tab_bar_list"

        // How a page looks.
        case warmBackground = "warm_background"

        // The mini player.
        case miniPlayerStyle = "mini_player_style"
        case floatingMiniPlayerSize = "floating_mini_player_size"

        // The player.
        case playerControls = "player_controls"
        case fullScreenPlayer = "full_screen_player"
        case fullScreenControlsPlacement = "full_screen_controls_placement"
        case holdToSpeedUp = "hold_to_speed_up"
        case backgroundPlayback = "background_playback"
        case autoPictureInPicture = "auto_picture_in_picture"
        case skipBackSeconds = "skip_back_seconds"
        case skipForwardSeconds = "skip_forward_seconds"
        case autoplayNextVideo = "autoplay_next_video"
        case iPadPlayerControls = "ipad_mac_player_controls"
        case videoQuality = "video_quality"

        // Lists and search.
        case playlistsSortOrder = "playlists_sort_order"
        case playlistVideosSortOrder = "playlist_videos_sort_order"
        case searchYouTubeSuggestions = "search_youtube_suggestions"

        // Downloads. The service's address and its token are credentials — see `DownloadSettings`.
        case downloadQuality = "download_quality"
        case downloadWifiOnly = "download_wifi_only"
        case downloadStorageLimit = "download_storage_limit_gb"

        // Notifications.
        case autoImportYouTubeNotifications = "auto_import_youtube_notifications"

        // The welcome.
        case onboardingStarted = "onboarding_started"
        case onboardingCompleted = "onboarding_completed"
    }

    /// Every key, spelled the way `UserDefaults` holds it.
    static var allKeys: [String] { Key.allCases.map(\.rawValue) }
}
