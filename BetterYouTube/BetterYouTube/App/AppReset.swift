import Foundation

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

/// Puts the app back to how it was before anything was typed into it.
///
/// Gathered in one place on purpose. The app's state is spread across five kinds of storage — a
/// couple of JSON files in Documents, the Downloads folder beside them, the preferences, the
/// keychain, and the web session's own cookie store — and a reset that clears four of the five is
/// worse than none at all, because what survives is invisible. Anything new that persists belongs
/// on this list; a setting belongs in `Preferences` as well, which is where the erase below reads
/// them from rather than spelling each one out here.
@MainActor
enum AppReset {
    /// Everything: both sign-ins, the API key, the preferences, the on-device library, the
    /// Downloads folder, notifications, the quota tally and the search history.
    static func eraseEverything() async {
        // The demo first, so what is erased below is the real library rather than the demo's.
        await DemoMode.shared.exit()
        await ICloudSyncService.shared.resetForDevice()
        // Stop playback first — it holds the audio session and a video that's about to have no
        // history entry to belong to.
        PlayerManager.shared.close()
        PlaybackPositionStore.shared.eraseLocalCopy()
        erasePreferences()
        PinnedListStore.shared.reload()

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
        DownloadSettings.shared.restoreDefaults()

        LibraryStore.shared.eraseLocalCopy()
        NotificationStore.shared.eraseEverything()
        StoredFile.eraseSetAside(in: Platform.dataFolder)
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

    /// Every setting the app keeps in `UserDefaults`, erased as one list.
    ///
    /// The list is `Preferences`, not this file, so that adding a setting cannot be a thing somebody
    /// has to remember here as well: a key declared there is erased by this loop, and one that is
    /// missing from it is a setting that would survive *Reset App* with nothing saying so.
    ///
    /// The credentials are not in it — the API key and the OAuth client ID are cleared through the
    /// stores that hold them, above, so that what the running app shows agrees with the defaults.
    /// The `store` is a parameter so a test can erase a scratch suite instead of the real one.
    static func erasePreferences(in store: UserDefaults = .standard) {
        for key in Preferences.allKeys {
            store.removeObject(forKey: key)
        }
    }
}
