import SwiftUI
import CloudKit
import UserNotifications
#if canImport(UIKit)
import UIKit
#endif
#if canImport(AppKit)
import AppKit
#endif

@main
struct BetterYouTubeApp: App {
    #if os(macOS)
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) private var appDelegate
    #else
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #endif

    // The stores the scene itself calls on. Every store is a singleton that lives as long as the
    // app, so they are reached rather than held as `@StateObject`s: held, each of them was
    // observed here, and any change to any of them — a download's progress, the docked player
    // shrinking as the tab bar does — drew the whole scene again, tab bar and all. Views watch
    // what they show themselves, through `appEnvironment`.
    private var player: PlayerManager { .shared }
    private var router: AppRouter { .shared }
    private var notifications: NotificationService { .shared }
    private var cloudSync: ICloudSyncService { .shared }

    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Thumbnails and avatars load through the shared URL cache, whose default is a few
        // megabytes — less than one screen of artwork, so scrolling back up fetched it all again.
        // YouTube's image servers allow two hours of caching and revalidate cheaply after that.
        URLCache.shared = URLCache(memoryCapacity: 64 * 1024 * 1024, diskCapacity: 300 * 1024 * 1024)
        // Answers the Data API from the demo's catalogue while a demo runs; declines otherwise.
        URLProtocol.registerClass(DemoURLProtocol.self)
    }

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .appEnvironment()
                .task(id: scenePhase) {
                    guard scenePhase == .active else { return }
                    await cloudSync.syncNow()
                    while !Task.isCancelled {
                        await NotificationStore.shared.importYouTubeIfDue()
                        do { try await Task.sleep(for: .seconds(60)) }
                        catch { return }
                    }
                }
                #if os(macOS)
                // A phone-shaped window is not a Mac app. This is wide enough for the sidebar
                // and a two-column feed, and tall enough that the expanded player has the
                // video *and* its details on screen at once.
                .frame(minWidth: 880, minHeight: 620)
                // A link, a search or a video handed over goes to the window that is open. Left to
                // itself, the system opened one more window for each.
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                #endif
        }
        #if os(macOS)
        .defaultSize(width: 1180, height: 820)
        .windowToolbarStyle(.unified)
        #endif
        // The Mac's menu bar — and the iPad's, which shows the same menus, with every shortcut
        // in them working from a keyboard on an iPad or an iPhone.
        .commands {
            PlayerCommands(player: player, router: router)
            #if os(macOS)
            UpdateCommands()
            #endif
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { player.savePlaybackPosition() }
            switch phase {
            case .active:
                Task {
                    await notifications.refreshAuthorizationStatus()
                    await BackgroundRefresh.checkForNewVideos()
                }
            case .background:
                BackgroundRefresh.schedule()
            default:
                break
            }
        }

        #if os(macOS)
        // ⌘, on a Mac opens a window, and this scene is what gives the app one for free —
        // including the File menu item, which is why there is no `appSettings` command below.
        // A scene does not inherit the environment of another, so the objects are attached
        // again here; `appEnvironment` is the one list of them.
        Settings {
            MacSettingsWindow()
                .appEnvironment()
        }
        #endif
    }
}

/// Hands a view every store the app runs on.
///
/// It exists because macOS has two scenes — the window and Settings — and a scene inherits
/// nothing from its neighbour, so this list would otherwise be written out twice and drift. Every
/// store here is a singleton that lives as long as the app; this puts them where views can find
/// them.
private extension View {
    func appEnvironment() -> some View {
        self
            .environmentObject(APIKeyStore.shared)
            .environmentObject(LibraryStore.shared)
            .environmentObject(WatchLaterStore.shared)
            .environmentObject(GoogleAuthService.shared)
            .environmentObject(RecentSearchStore.shared)
            .environmentObject(NotificationStore.shared)
            .environmentObject(NotificationService.shared)
            .environmentObject(AppRouter.shared)
            .environmentObject(PlayerManager.shared)
            .environmentObject(QuotaTracker.shared)
            .environmentObject(YouTubeWebSession.shared)
            .environmentObject(DownloadStore.shared)
            .environmentObject(DownloadManager.shared)
            .environmentObject(DownloadSettings.shared)
            .tint(.red)
    }
}

#if os(iOS)

/// Only here for the three things SwiftUI's lifecycle can't do: registering the background task
/// before launch finishes, owning the notification-center delegate, and being handed the
/// background downloads' completion handler.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func applicationWillTerminate(_ application: UIApplication) {
        PlayerManager.shared.savePlaybackPosition()
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        BackgroundRefresh.register()
        UNUserNotificationCenter.current().delegate = NotificationService.shared
        NotificationService.shared.configure()
        application.registerForRemoteNotifications()
        Task { @MainActor in WatchPhoneBridge.shared.start() }
        return true
    }

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        guard CKNotification(fromRemoteNotificationDictionary: userInfo)?.containerIdentifier == ICloudSyncService.containerIdentifier else {
            completionHandler(.noData)
            return
        }
        Task { @MainActor in
            await ICloudSyncService.shared.syncNow()
            completionHandler(.noData)
        }
    }

    /// iOS relaunched the app to say a download finished while it was gone.
    ///
    /// The handler has to be kept and called once the session has finished reporting, which is
    /// what tells the system the app is done and can be suspended again. Skipping it is how a
    /// background download ends up being blamed for the battery it didn't spend.
    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        Task { @MainActor in
            DownloadManager.shared.backgroundCompletionHandler = completionHandler
        }
    }
}

#else

/// The Mac's half of the same job, minus the parts the Mac doesn't have.
///
/// There is no `BGTaskScheduler` to register with and no relaunch-for-downloads handshake: a Mac
/// app that is open is running, so `BackgroundRefresh` keeps its own clock (see that file), and a
/// background `URLSession` simply carries on in the same process. What is left is the notification
/// delegate, which is owned here for the same reason as on iOS — it has to exist before the first
/// notification can be delivered.
final class MacAppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillTerminate(_ notification: Notification) {
        PlayerManager.shared.savePlaybackPosition()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = NotificationService.shared
        NotificationService.shared.configure()
        NSApplication.shared.registerForRemoteNotifications()
        BackgroundRefresh.startPolling()
    }

    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        guard CKNotification(fromRemoteNotificationDictionary: userInfo)?.containerIdentifier == ICloudSyncService.containerIdentifier else { return }
        Task { @MainActor in await ICloudSyncService.shared.syncNow() }
    }

    /// One window, and closing it means you are done — the app has no document to leave open
    /// behind an empty menu bar.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    /// Clicking the Dock icon with the window closed brings the app back rather than doing
    /// nothing.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        true
    }
}

#endif

/// The menu bar, on a Mac and on an iPad.
///
/// Every one of these is something the iPhone offers as a gesture — a tap on the bar, a flick
/// down, turning the phone on its side — and a Mac has no gesture for any of them. A menu item is
/// the Mac's version of an affordance being discoverable, and the keyboard shortcut is what makes
/// it quicker than the phone's.
struct PlayerCommands: Commands {
    @ObservedObject var player: PlayerManager
    @ObservedObject var router: AppRouter
    @ObservedObject private var pins = PinnedListStore.shared

    var body: some Commands {
        // No `appSettings` group here on purpose: the `Settings` scene gives the app ⌘, and the
        // menu item that opens it, and replacing that would only take it away again.

        // Every shortcut below carries ⌘. That rules out the one the hand reaches for — space,
        // which is what Music, TV and QuickTime use — and it is deliberate: AppKit offers a key
        // event to the main menu *before* the focused view, so a menu item on a bare key takes
        // the space bar away from the search field, and ⌘←/⌘→ take away move-to-start-of-line.
        // A shortcut that breaks typing is worse than one more modifier.
        CommandMenu("Playback") {
            Button(player.isPlaying ? "Pause" : "Play") {
                player.togglePlayPause()
            }
            .keyboardShortcut("p", modifiers: .command)
            .disabled(player.currentVideo == nil)

            Divider()

            // The lengths chosen in Settings → Playback, as the player's own buttons use.
            Button("Back \(SkipIntervalPreference.back) Seconds") {
                player.seek(to: player.progress.currentTime - Double(SkipIntervalPreference.back))
            }
            .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            .disabled(player.currentVideo == nil)

            Button("Forward \(SkipIntervalPreference.forward) Seconds") {
                player.seek(to: player.progress.currentTime + Double(SkipIntervalPreference.forward))
            }
            .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
            .disabled(player.currentVideo == nil)

            Button("Next Video") { player.playNext() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(player.upNext.isEmpty)

            Divider()

            Button(player.isExpanded ? "Minimize Player" : "Open Player") {
                if player.isExpanded {
                    player.collapse()
                } else {
                    player.expand()
                }
            }
            .keyboardShortcut("p", modifiers: [.command, .shift])
            .disabled(player.currentVideo == nil)

            #if os(macOS)
            // A phone or iPad goes full screen by turning it; a window has to be asked.
            Button(player.isFullScreen || player.isSystemFullScreen ? "Exit Full Screen" : "Full Screen") {
                player.toggleFullScreen()
            }
            .keyboardShortcut("f", modifiers: [.command, .shift])
            .disabled(player.currentVideo == nil)
            #endif

            Button("Stop Playback") { player.close() }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(player.currentVideo == nil)
        }

        CommandGroup(after: .sidebar) {
            Divider()
            Button("Home") { router.go(to: .home) }
                .keyboardShortcut("1", modifiers: .command)
            Button("Search") { router.go(to: .search) }
                .keyboardShortcut("2", modifiers: .command)
            Button("Library") { router.go(to: .library) }
                .keyboardShortcut("3", modifiers: .command)
            if let list = pins.list {
                Button(list.title) { router.go(to: .pinned) }
                    .keyboardShortcut("4", modifiers: .command)
            }
        }
    }
}
