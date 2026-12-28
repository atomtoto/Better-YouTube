import Foundation
import UserNotifications

/// File-scope so the nonisolated delegate methods can read them without hopping actors.
private enum NotificationIdentifier {
    static let category = "NEW_VIDEO"
    static let watchLater = "WATCH_LATER"
    static let open = "OPEN_VIDEO"
}

/// Local notifications for new uploads: permission, delivery (with artwork and actions),
/// and handling taps so they open the right video.
@MainActor
final class NotificationService: NSObject, ObservableObject {
    static let shared = NotificationService()

    @Published private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined

    private override init() {
        super.init()
    }

    /// Registers the notification category and its actions. Called at launch.
    func configure() {
        let watchLater = UNNotificationAction(
            identifier: NotificationIdentifier.watchLater,
            title: String(localized: "Watch Later"),
            options: []
        )
        let open = UNNotificationAction(
            identifier: NotificationIdentifier.open,
            title: String(localized: "Watch Now"),
            options: [.foreground]
        )
        let category = UNNotificationCategory(
            identifier: NotificationIdentifier.category,
            actions: [open, watchLater],
            intentIdentifiers: [],
            options: []
        )
        UNUserNotificationCenter.current().setNotificationCategories([category])
        Task { await refreshAuthorizationStatus() }
    }

    func refreshAuthorizationStatus() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        authorizationStatus = settings.authorizationStatus
    }

    @discardableResult
    func requestAuthorization() async -> Bool {
        let granted = (try? await UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        await refreshAuthorizationStatus()
        return granted
    }

    /// Asks for permission the first time something needs it. False when it had already been
    /// refused: the system won't ask again, and only its Settings can change that.
    func requestAuthorizationIfNeeded() async -> Bool {
        await refreshAuthorizationStatus()
        guard authorizationStatus == .notDetermined else { return authorizationStatus != .denied }
        await requestAuthorization()
        // Whatever the answer, it has just been given: there is nothing to add to it.
        return true
    }

    /// Announces new uploads, a few at most so that a quiet week doesn't turn into a wall of
    /// banners: the rest are in the inbox.
    func announce(_ videos: [Video]) async {
        guard !videos.isEmpty else { return }
        for video in videos.prefix(5) {
            guard !Task.isCancelled else { return }
            await post(for: video)
        }
        await updateBadge()
    }

    /// Delivers one "new video" notification, with the thumbnail attached when it can be fetched.
    func post(for video: Video) async {
        guard authorizationStatus == .authorized || authorizationStatus == .provisional else { return }

        let content = UNMutableNotificationContent()
        content.title = video.channelTitle.isEmpty ? String(localized: "New Video") : video.channelTitle
        content.body = video.title
        content.sound = .default
        content.categoryIdentifier = NotificationIdentifier.category
        content.threadIdentifier = video.channelId
        content.userInfo = [
            "videoId": video.id,
            "title": video.title,
            "channelId": video.channelId,
            "channelTitle": video.channelTitle,
            "thumbnailURL": video.thumbnailURL?.absoluteString ?? ""
        ]
        if let attachment = await Self.attachment(for: video) {
            content.attachments = [attachment]
        }
        content.badge = NSNumber(value: NotificationStore.shared.unreadCount)

        let request = UNNotificationRequest(
            identifier: "new-video-\(video.id)",
            content: content,
            trigger: nil // deliver immediately
        )
        try? await UNUserNotificationCenter.current().add(request)
    }

    /// Says that a download stopped while the app was away. Opening the app is where trying again
    /// is offered — see `DownloadFailureAlert`.
    func postDownloadFailure(of video: Video, message: String) async {
        guard authorizationStatus == .authorized || authorizationStatus == .provisional else { return }

        let content = UNMutableNotificationContent()
        content.title = String(localized: "Download failed")
        content.subtitle = video.title
        content.body = message
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: "download-failed-\(video.id)",
            content: content,
            trigger: nil // deliver immediately
        )
        try? await UNUserNotificationCenter.current().add(request)
    }

    func updateBadge() async {
        let count = NotificationStore.shared.unreadCount
        try? await UNUserNotificationCenter.current().setBadgeCount(count)
    }

    /// Drops everything queued and everything already delivered. For the reset in Settings: a
    /// banner left in Notification Centre would open a video the app no longer knows.
    func cancelAll() {
        let centre = UNUserNotificationCenter.current()
        centre.removeAllPendingNotificationRequests()
        centre.removeAllDeliveredNotifications()
    }

    private static func attachment(for video: Video) async -> UNNotificationAttachment? {
        guard let url = video.thumbnailURL else { return nil }
        guard let (data, _) = try? await URLSession.shared.data(from: url) else { return nil }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notification-artwork", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let fileURL = directory.appendingPathComponent("\(video.id).jpg")
        guard (try? data.write(to: fileURL, options: .atomic)) != nil else { return nil }
        return try? UNNotificationAttachment(identifier: video.id, url: fileURL)
    }
}

// MARK: - UNUserNotificationCenterDelegate

// `@preconcurrency` lets the tap handler below stay on the main actor. UIKit asserts that the
// completion handler behind the async `didReceive` is called on the main thread; a `nonisolated`
// async version finishes on a background executor and the app aborts as soon as a notification
// is tapped.
extension NotificationService: @preconcurrency UNUserNotificationCenterDelegate {
    /// Show banners even while the app is open, like YouTube does.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let userInfo = response.notification.request.content.userInfo
        guard let videoId = userInfo["videoId"] as? String else { return }

        if response.actionIdentifier == NotificationIdentifier.watchLater {
            let video = Video(
                id: videoId,
                title: userInfo["title"] as? String ?? "",
                channelId: userInfo["channelId"] as? String ?? "",
                channelTitle: userInfo["channelTitle"] as? String ?? "",
                description: "",
                thumbnailURL: (userInfo["thumbnailURL"] as? String).flatMap(URL.init(string:)),
                publishedAt: nil
            )
            await WatchLaterStore.shared.add(video)
        } else {
            AppRouter.shared.open(videoId: videoId)
        }

        if let item = NotificationStore.shared.items.first(where: { $0.videoId == videoId }) {
            NotificationStore.shared.markRead(item)
            await updateBadge()
        }
    }
}
