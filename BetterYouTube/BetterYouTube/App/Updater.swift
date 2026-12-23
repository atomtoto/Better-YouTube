#if os(macOS)
import Sparkle
import SwiftUI

/// The Mac app's updates, from the appcast the project's site serves.
///
/// The feed's address and the public key every release is signed with live in `Info-macOS.plist`;
/// nothing here would have to change if either moved. Sparkle checks once a day by itself
/// (`SUEnableAutomaticChecks`), and the app menu and Settings can ask for one now, or turn the
/// daily check off.
///
/// A Mac install is sandboxed, so Sparkle installs through its Installer service rather than by
/// replacing the bundle itself — hence `SUEnableInstallerLauncherService` and the two mach-lookup
/// exceptions in the entitlements.
///
/// Nothing of this exists on iOS, where the App Store does the updating and Sparkle doesn't build.
@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()

    /// Sparkle's, not ours: the preference lives in `UserDefaults`, under the key the
    /// Info.plist entry names, and outlives any object here. Read through so Settings shows what
    /// Sparkle will actually do.
    var automaticallyChecksForUpdates: Bool {
        get { controller.updater.automaticallyChecksForUpdates }
        set {
            // A computed property is invisible to SwiftUI; saying it changed is what redraws the
            // toggle. Sparkle writes the preference and never reads it back from us.
            objectWillChange.send()
            controller.updater.automaticallyChecksForUpdates = newValue
        }
    }

    /// False while a check runs: Sparkle refuses a second one, and a menu item that looks
    /// clickable and does nothing is worse than a greyed one.
    var canCheckForUpdates: Bool { controller.updater.canCheckForUpdates }

    private let controller: SPUStandardUpdaterController

    private init() {
        // Started here rather than on the first menu click: `startingUpdater` is what schedules
        // the daily check, and Sparkle wants to be started once, early, not built on demand.
        controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
    }

    func checkForUpdates() {
        controller.checkForUpdates(nil)
    }
}

/// The app menu's *Check for Updates…*, where Apple puts it: right under *About*.
struct UpdateCommands: Commands {
    @ObservedObject private var updater = Updater.shared

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") { updater.checkForUpdates() }
                .disabled(!updater.canCheckForUpdates)
        }
    }
}
#endif
