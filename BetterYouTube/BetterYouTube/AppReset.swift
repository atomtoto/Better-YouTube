import Foundation

/// Puts the app back to how it was before anything was typed into it.
///
/// Gathered in one place on purpose. The app's state is spread across five kinds of storage — a
/// couple of JSON files in Documents, the Downloads folder beside them, a handful of `UserDefaults`
/// keys, the keychain, and the web session's own cookie store — and a reset that clears four of
/// the five is worse than none at all, because what survives is invisible. Anything new that
/// persists belongs on this list.
/// Says that an erase happened, and nothing else.
///
/// Screens don't only hold what is on disk — Settings holds a draft per text field and a result
/// banner per action, none of which the stores know about. While all of those lived in one type
/// the reset could clear them by hand, and that stopped being true the moment the sections moved
/// into files of their own.
///
/// So a screen holding state of its own keys itself on this counter and is rebuilt from the
/// stores, which by the time it is bumped are empty. See `SettingsView` and `MacSettingsWindow`.
///
/// On the main actor, like the views that observe it and `AppReset`, the one thing that writes to
/// it. Views are main-actor types, so holding it as an `@ObservedObject` default value is fine.
@MainActor
final class AppResetSignal: ObservableObject {
    static let shared = AppResetSignal()

    @Published fileprivate(set) var generation = 0

    private init() {}
}

@MainActor
enum AppReset {
    /// Everything: both sign-ins, the API key, the on-device library, the Downloads folder,
    /// notifications, the quota tally and the search history.
    static func eraseEverything() async {
        // The demo first, so what is erased below is the real library rather than the demo's.
        await DemoMode.shared.exit()
        await ICloudSyncService.shared.resetForDevice()
        // Stop playback first — it holds the audio session and a video that's about to have no
        // history entry to belong to.
        PlayerManager.shared.close()
        PlaybackPositionStore.shared.eraseLocalCopy()
        UserDefaults.standard.removeObject(forKey: MiniPlayerStyle.storageKey)
        UserDefaults.standard.removeObject(forKey: FloatingMiniPlayerSize.storageKey)
        UserDefaults.standard.removeObject(forKey: PlaylistsSortOrder.storageKey)
        UserDefaults.standard.removeObject(forKey: PlaylistVideosSortOrder.storageKey)
        UserDefaults.standard.removeObject(forKey: PlayerManager.autoplayKey)
        UserDefaults.standard.removeObject(forKey: HoldToSpeedUpPreference.storageKey)
        UserDefaults.standard.removeObject(forKey: SkipIntervalPreference.backKey)
        UserDefaults.standard.removeObject(forKey: SkipIntervalPreference.forwardKey)
        UserDefaults.standard.removeObject(forKey: PlayerControlsPreference.storageKey)
        UserDefaults.standard.removeObject(forKey: FullScreenPlayerPreference.storageKey)
        UserDefaults.standard.removeObject(forKey: FullScreenControlsPlacement.storageKey)
        UserDefaults.standard.removeObject(forKey: BackgroundPlaybackPreference.storageKey)
        UserDefaults.standard.removeObject(forKey: AutoPictureInPicturePreference.storageKey)
        UserDefaults.standard.removeObject(forKey: SettingsTabPreference.storageKey)
        UserDefaults.standard.removeObject(forKey: SearchTabPreference.storageKey)
        UserDefaults.standard.removeObject(forKey: LaunchSectionPreference.storageKey)
        UserDefaults.standard.removeObject(forKey: OnboardingProgress.startedKey)
        UserDefaults.standard.removeObject(forKey: OnboardingProgress.completedKey)

        // The two sign-ins. The web session's cookies live in a data store of their own, which
        // is why this one is async.
        GoogleAuthService.shared.signOut()
        GoogleAuthService.shared.clientId = ""
        await YouTubeWebSession.shared.signOut()
        YouTubeWebSession.shared.rendering = .nativeCards

        // The account-backed caches, which belong to a sign-in that is now gone.
        WatchLaterStore.shared.reset()

        // Everything kept on the device. Downloads go first and as one step: the manager has to
        // stop its transfers before the folder is removed, or a background task iOS is still
        // running writes the file straight back after the delete.
        DownloadManager.shared.removeAll()
        DownloadSettings.shared.backend = .local
        DownloadSettings.shared.endpoint = ""
        DownloadSettings.shared.token = ""

        LibraryStore.shared.eraseLocalCopy()
        NotificationStore.shared.eraseEverything()
        RecentSearchStore.shared.clear()
        QuotaTracker.shared.reset()
        APIKeyStore.shared.apiKey = ""
        ICloudSyncService.shared.finishDeviceReset()

        // Pending banners refer to videos the app no longer knows anything about.
        NotificationService.shared.cancelAll()
        await NotificationService.shared.updateBadge()

        // Last, so nothing is rebuilt from a store that hasn't been cleared yet.
        AppResetSignal.shared.generation += 1
    }
}
