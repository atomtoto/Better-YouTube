import SwiftUI

struct RootTabView: View {
    @ObservedObject private var reset = AppResetSignal.shared
    @ObservedObject private var demo = DemoMode.shared
    @ObservedObject private var pins = PinnedListStore.shared
    @EnvironmentObject private var apiKeyStore: APIKeyStore
    @EnvironmentObject private var auth: GoogleAuthService
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var notificationStore: NotificationStore
    // No player here: see `PlayerLayer`.
    /// Search's state, held here so links and Siri can run a search, and a search survives
    /// switching sections on a Mac. Held without being watched: nothing here shows it, and each
    /// letter typed drew all this again.
    @State private var search = SearchViewModel()
    @State private var showsOnboarding = false
    /// The screen's safe area — the camera's side and the home indicator's strip. The player,
    /// laid out over all of it in full screen, has no other way to know where they are.
    @State private var screenSafeArea = EdgeInsets()
    @AppStorage(OnboardingProgress.startedKey) private var hasStartedOnboarding = false
    @AppStorage(OnboardingProgress.completedKey) private var hasCompletedOnboarding = false
    #if os(iOS)
    @AppStorage(SettingsTabPreference.storageKey) private var showsSettingsTab = false
    #endif

    var body: some View {
        ZStack(alignment: .bottom) {
            Group {
                #if os(macOS)
                sidebarSections
                #else
                AppTabs(search: search, unreadCount: notificationStore.unreadCount, openTab: router.selectedTab)
                    .equatable()
                #endif
            }
            // Every screen starts over when a demo begins or ends: what they hold in memory
            // belongs to the library and account being swapped out.
            .id(demo.isActive)
            PlayerLayer(screenSafeArea: screenSafeArea)
        }
        // Only the sides: the player has no use for the bottom, which the keyboard changes.
        .onGeometryChange(for: EdgeInsets.self) {
            EdgeInsets(top: 0, leading: $0.safeAreaInsets.leading, bottom: 0, trailing: $0.safeAreaInsets.trailing)
        } action: {
            screenSafeArea = $0
        }
        .sheet(isPresented: $showsOnboarding) {
            OnboardingView {
                hasCompletedOnboarding = true
                showsOnboarding = false
            }
            .interactiveDismissDisabled()
        }
        .sheet(item: $router.pendingDownloadConfig) { link in
            DownloadConfigImportView(link: link)
        }
        .onOpenURL { url in
            router.open(url)
        }
        .onAppear {
            presentOnboardingIfNeeded()
        }
        .onChange(of: demo.isActive) { _, active in
            startOver()
            if active { showsOnboarding = false }
        }
        // Ending a demo with nothing set up brings the welcome back.
        .onChange(of: hasCompletedOnboarding) { _, completed in
            if !completed { presentOnboardingIfNeeded() }
        }
        .onChange(of: reset.generation) { _, _ in
            startOver()
            hasStartedOnboarding = true
            hasCompletedOnboarding = false
            showsOnboarding = true
        }
        // Cleared, then followed in a task of its own. A `.task(id:)` here cancelled itself:
        // clearing the request changes the id, SwiftUI cancels the running task, and the
        // lookup it was waiting on failed as cancelled — a tapped notification opened nothing.
        .onChange(of: router.pendingLink, initial: true) { _, link in
            guard let link else { return }
            router.pendingLink = nil
            Task { await router.follow(link) }
        }
        .onChange(of: router.pendingSearch, initial: true) { _, term in
            guard let term else { return }
            router.pendingSearch = nil
            search.search(term: term)
        }
        .alert("Couldn't Open Link", isPresented: Binding(
            get: { router.linkError != nil },
            set: { if !$0 { router.linkError = nil } }
        )) {
            Button("OK", role: .cancel) { router.linkError = nil }
        } message: {
            Text(router.linkError ?? "")
        }
        .audioExtractionAlert()
        .downloadFailureAlert()
        // Its tab gone, the section open goes back to Library, where it was.
        .onChange(of: pins.list?.id) { _, id in
            if id == nil && router.selectedTab == .pinned {
                router.selectedTab = .library
            }
        }
        .onChange(of: router.pendingVideoId, initial: true) { _, videoId in
            guard let videoId else { return }
            router.pendingVideoId = nil
            // A tapped notification is in the inbox, which already knows the title and channel.
            let known = notificationStore.items.first { $0.videoId == videoId }?.video
            Task { await PlayerManager.shared.open(videoId: videoId, fallback: known) }
        }
        #if os(iOS)
        .onChange(of: showsSettingsTab) { _, visible in
            if !visible && router.selectedTab == .settings {
                router.selectedTab = .library
            }
        }
        #endif
    }

    /// Closes what was opened in a library that is gone: the demo's, the one it stood in for, or
    /// the one just erased.
    private func startOver() {
        search.reset()
        router.homePath = NavigationPath()
    }

    private func presentOnboardingIfNeeded() {
        guard !hasCompletedOnboarding else { return }
        // Existing installs already configured with a key or OAuth should not see a new
        // welcome screen after updating. An unfinished first-run flow should resume.
        if !hasStartedOnboarding && (apiKeyStore.hasKey || auth.isSignedIn) {
            hasCompletedOnboarding = true
            return
        }
        hasStartedOnboarding = true
        showsOnboarding = true
    }

#if os(macOS)

    /// The Mac's shape: the same sections as a source list down the side.
    ///
    /// A `TabView` on macOS becomes a row of segments across the top of the window, which is a
    /// preferences pane rather than an app. A sidebar is where a Mac app of this shape — Music,
    /// Podcasts, TV — puts its sections, and it leaves the top of the window to the screen's own
    /// title and toolbar.
    private var sidebarSections: some View {
        NavigationSplitView {
            // A source list's selection is optional — clicking the empty space below the rows
            // clears it — while the app always has a section open. Dropping the nil rather than
            // acting on it is what keeps those two facts from disagreeing.
            List(selection: Binding(
                get: { Optional(router.selectedTab) },
                set: { if let tab = $0 { router.selectedTab = tab } }
            )) {
                Label("Home", systemImage: "play.circle.fill")
                    .badge(notificationStore.unreadCount)
                    .tag(AppRouter.Tab.home)
                Label("Search", systemImage: "magnifyingglass")
                    .tag(AppRouter.Tab.search)
                Label("Library", systemImage: "rectangle.stack.badge.play.fill")
                    .tag(AppRouter.Tab.library)
                if let list = pins.list {
                    Label(list.title, systemImage: list.symbol)
                        .tag(AppRouter.Tab.pinned)
                }
                // No Settings row: on a Mac it is a window, opened with ⌘, from the app menu
                // like every other Mac app's. See the `Settings` scene in `BetterYouTubeApp`.
            }
            .navigationSplitViewColumnWidth(min: 178, ideal: 205, max: 280)
        } detail: {
            SectionScreen(tab: router.selectedTab, search: search)
                .modifier(MacPlayerActionsToolbar())
        }
        // The docked player floats over the bottom of the window rather than sitting in a tab
        // bar's row, so the content underneath is given its height to keep clear of. Without
        // this the last row of every list hides behind the bar.
        .safeAreaInset(edge: .bottom) {
            DockedPlayerClearance()
        }
    }

#endif
}

/// The player that lives above every screen, so playback survives navigation and tab switches.
///
/// A view of its own because it watches the player, which at times changes several times a
/// second: watched by the root view, every change drew the root again, and with it the tab bar
/// handed its tabs again — which took the open section off the screen and dropped the scroll
/// under the finger. Only this is drawn again now.
private struct PlayerLayer: View {
    let screenSafeArea: EdgeInsets
    @EnvironmentObject private var player: PlayerManager
    #if os(macOS)
    @Environment(\.colorScheme) private var colorScheme
    @State private var contentColorScheme: ColorScheme?
    #endif

    var body: some View {
        PlayerContainerView(screenSafeArea: screenSafeArea)
            // It keeps its place when the keyboard comes up — in Search, that means the keyboard
            // covers it rather than shoving it up the screen.
            .ignoresKeyboardInset()
            // Full screen, the player takes the notch's side and the home indicator's strip too.
            // Set aside here rather than inside the player: there it had no effect, and the video
            // stopped short of the bottom with wider bars at its sides.
            .ignoresSafeArea(.container, edges: player.isFullScreen ? .all : [])
            .handsOffPlayback(player)
            #if os(macOS)
            // Keep the page's appearance while the window's native toolbar uses dark glass.
            // Capture it as expansion begins, before the toolbar's preference reaches the window.
            .environment(\.colorScheme, contentColorScheme ?? colorScheme)
            .onReceive(player.$isExpanded.removeDuplicates()) { expanded in
                contentColorScheme = expanded ? colorScheme : nil
            }
            #endif
    }
}

#if os(macOS)
/// Room under the sections for the docked player while there is one. A view of its own so that
/// only it is drawn again as the player changes — see `PlayerLayer`.
private struct DockedPlayerClearance: View {
    @EnvironmentObject private var player: PlayerManager

    var body: some View {
        Color.clear.frame(height: player.currentVideo == nil ? 0 : 84)
    }
}
#endif

/// Whichever section is selected, in its own navigation stack. Shared by the tab bar and the
/// Mac's sidebar, so a screen never has to know whether it was reached from a tab or from a
/// sidebar row.
private struct SectionScreen: View {
    let tab: AppRouter.Tab
    let search: SearchViewModel
    @EnvironmentObject private var router: AppRouter

    var body: some View {
        switch tab {
        case .home:
            NavigationStack(path: $router.homePath) { HomeView() }
        case .search:
            SearchStack(search: search)
        case .library:
            NavigationStack { LibraryView() }
        case .pinned:
            NavigationStack { PinnedListScreen() }
        case .settings:
            NavigationStack { SettingsView() }
        }
    }
}

/// Search and the pages open over it, which the model keeps: a search closes them, and a link
/// pasted in the field opens one. A view of its own because it watches the model for that, which
/// changes all through a search: only this is drawn again then, and not the tab view around it.
private struct SearchStack: View {
    @ObservedObject var search: SearchViewModel
    @FocusState private var isFieldFocused: Bool
    #if os(iOS)
    @AppStorage(SearchTabPreference.storageKey) private var searchInTabBar = false
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    @State private var memory = FieldMemory()
    #endif

    var body: some View {
        NavigationStack(path: $search.path) {
            SearchView(
                viewModel: search,
                isFieldFocused: $isFieldFocused,
                fieldPlacement: isFieldUnderTitle ? .underTitle : .searchTab
            )
        }
        #if os(iOS)
        // Rebuilt when its field moves between the bottom and the title: moved in place, the
        // field under the title was drawn without its capsule.
        .id(isFieldUnderTitle)
        // The button that turns into the field focuses it each time Search is put on the screen,
        // whatever there is to show: the keyboard came up over the results come back to, or
        // brought by a link, and over the video open over all this. What the reader didn't ask
        // for is undone.
        .background { ScreenWatcher { expectFocus() } }
        .onChange(of: search.submissions) {
            memory.leftWhileTyping = false
            if !isFieldUnderTitle { memory.openedAt = .now }
        }
        .onChange(of: scenePhase) { old, _ in
            if old == .active { memory.leftWhileTyping = isFieldFocused }
        }
        .task(id: scenePhase) {
            guard scenePhase == .active, memory.leftWhileTyping else { return }
            // Once the screen has been taken off and put back for the last time.
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, memory.leftWhileTyping else { return }
            memory.leftWhileTyping = false
            // A phone gives the field its focus back by itself, an iPad doesn't.
            if search.path.isEmpty, AppRouter.shared.selectedTab == .search, !PlayerManager.shared.isExpanded {
                isFieldFocused = true
            }
        }
        .onChange(of: isFieldFocused) { _, isFocused in
            guard isFocused else { return }
            // From here on the field is the reader's, whatever comes to take it and give it back.
            guard isFocusUnasked else { memory.openedAt = nil; return }
            Task {
                // Said again until it is heard: a field still on its way to the screen isn't
                // listening yet.
                while isFieldFocused, isFocusUnasked {
                    isFieldFocused = false
                    try? await Task.sleep(for: .milliseconds(350))
                }
            }
        }
        #endif
    }

    #if os(iOS)
    /// Notes that the system is about to focus the field, if it is on the screen — a page opened
    /// over Search has none — and the reader isn't in the middle of typing.
    private func expectFocus() {
        guard !isFieldUnderTitle, search.path.isEmpty, !memory.leftWhileTyping else { return }
        if !isFieldFocused || isFocusUnasked { memory.openedAt = .now }
    }

    /// Whether the field was focused by the system, over something there is to look at. The
    /// reader's own way to it is a finger on the screen, just before.
    private var isFocusUnasked: Bool {
        guard let openedAt = memory.openedAt, openedAt.duration(to: .now) < .seconds(3),
              !search.isReadyToType || PlayerManager.shared.isExpanded else { return false }
        guard let touch = PassiveTap.lastTouch, touch > openedAt else { return true }
        return touch.duration(to: .now) > .seconds(2)
    }
    #endif

    /// Along the bottom when Search is a button of its own there, which turns into the field.
    /// Under the title when it is a tab like the others, and when the tabs run along the top, as
    /// on an iPad: the system folds the field into one more button there, and typing waits for it.
    private var isFieldUnderTitle: Bool {
        #if os(iOS)
        searchInTabBar || (horizontalSizeClass == .regular && verticalSizeClass == .regular)
        #else
        false
        #endif
    }
}

#if os(iOS)
/// What `SearchStack` remembers of its field. Kept where changing it draws nothing again: UIKit
/// puts screens up while SwiftUI is drawing, when none of its state may change.
private final class FieldMemory {
    /// When Search was last put on the screen, or asked to search, until its field is the reader's.
    var openedAt: ContinuousClock.Instant?
    /// Whether the app was left in the middle of typing, which coming back goes on with.
    var leftWhileTyping = false
}

/// The tab bar and the sections in it, in a view of its own so it is drawn again only when what
/// it shows changes.
///
/// Each time the tab view is drawn again, SwiftUI hands UIKit its tabs again, and UIKit takes the
/// open section off the screen and puts it back. Drawn along with the root view — whenever the
/// player changed, several times a second while the docked bar follows the tab bar — that
/// cancelled a scroll under the finger the moment the tab bar minimized; and in Search, whose tab
/// bar sits minimized, putting the section back grew the tab bar, the docked bar grew with it,
/// and the two never settled. What this takes compares equal across the root's redraws, so SwiftUI
/// leaves it alone. Nothing here watches the player.
///
/// Nor the router, which every search and link asked for from outside goes through: Search was
/// put back as its results came in, and raised its keyboard over them. The open section, which is
/// all the tabs need of it, is handed over instead.
///
/// The unread count waits while Search is open, for the same reason. It changes by itself, as
/// videos come in, and the keyboard rose over the results, or went away under the fingers on an
/// iPad.
///
/// Compared by hand: SwiftUI's own comparison finds every new copy different, by the box
/// `tabBarTop` starts with. What it watches itself — the two settings and the chosen list — still
/// draws it again when they change.
private struct AppTabs: View, Equatable {
    let search: SearchViewModel
    let unreadCount: Int
    let openTab: AppRouter.Tab
    @AppStorage(SettingsTabPreference.storageKey) private var showsSettingsTab = false
    @AppStorage(SearchTabPreference.storageKey) private var searchInTabBar = false
    @ObservedObject private var pins = PinnedListStore.shared
    /// Where the tab bar's row starts, in window coordinates. A tab's content is the one place
    /// that knows: its bottom safe area is the tab bar plus the home indicator. Kept where
    /// changing it draws nothing again — it changes as the tab bar minimizes, mid-scroll — since
    /// it is only read when the tab bar is touched.
    @State private var tabBarTop = TabBarTop()

    nonisolated static func == (lhs: AppTabs, rhs: AppTabs) -> Bool {
        lhs.search === rhs.search && lhs.openTab == rhs.openTab
            && (lhs.unreadCount == rhs.unreadCount || rhs.openTab == .search)
    }

    /// Straight to the router and back, for a tab to be open as soon as it is tapped.
    private var selection: Binding<AppRouter.Tab> {
        Binding(get: { AppRouter.shared.selectedTab }, set: { AppRouter.shared.selectedTab = $0 })
    }

    var body: some View {
        TabView(selection: selection) {
            Tab("Home", systemImage: "play.circle.fill", value: AppRouter.Tab.home) {
                tab(.home)
            }
            .badge(unreadCount)

            // By default the search role lifts Search out of the bar into a button of its own at
            // the end, which turns into the search field along the bottom when selected — in
            // thumb reach, like the field this app used to draw itself. Settings can put it back
            // in the bar as an ordinary tab, with its field under the title. See `SearchView`.
            Tab("Search", systemImage: "magnifyingglass", value: AppRouter.Tab.search,
                role: searchInTabBar ? nil : .search) {
                tab(.search)
            }

            Tab("Library", systemImage: "tray.full.fill", value: AppRouter.Tab.library) {
                tab(.library)
            }

            if let list = pins.list {
                Tab(list.tabTitle, systemImage: list.symbol, value: AppRouter.Tab.pinned) {
                    tab(.pinned)
                }
            }

            if showsSettingsTab {
                Tab("Settings", systemImage: "gearshape.fill", value: AppRouter.Tab.settings) {
                    tab(.settings)
                }
            }
        }
        // Lifts the search tab out of the bar and turns it into the field along the bottom.
        .tabViewSearchActivation(searchInTabBar ? .automatic : .searchTabSelection)
        // Shrink the floating tab bar as you scroll down, the way Apple's own apps do; a flick
        // back up restores it. The player bar above it follows it, see
        // `TabBarMinimizationWatcher`.
        .tabBarMinimizeBehavior(.onScrollDown)
        // Touching the shrunk tab bar brings it back without any scroll, which the player bar
        // has no other way to hear about when the tab bar's state can't be read. See
        // `PassiveTap` for why it isn't a SwiftUI gesture.
        .gesture(PassiveTap { [tabBarTop] location in
            if location.y >= tabBarTop.y { PlayerManager.shared.tabBarWasTouched() }
        })
        // The keyboard is each section's to make room for, which it does on its own. Made room
        // for here as well, the tab view was laid out again as the keyboard came up and handed
        // UIKit its tabs again, which took the search field's focus, put the keyboard away, and
        // gave the field its focus back — over and over, as long as Search was open.
        .ignoresSafeArea(.keyboard)
    }

    /// A section's screen, measuring where the tab bar's row starts on the way.
    private func tab(_ tab: AppRouter.Tab) -> some View {
        SectionScreen(tab: tab, search: search)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.frame(in: .global).maxY - proxy.safeAreaInsets.bottom
            } action: { [tabBarTop] top in
                tabBarTop.y = top
            }
    }
}

/// See `AppTabs.tabBarTop`.
private final class TabBarTop {
    var y = CGFloat.infinity
}

/// Hears each time UIKit puts a screen up.
///
/// SwiftUI's `onAppear` only tells of the first. When anything around the tab view changes — the
/// app left or come back to, the phone turned, dark mode, the text size — SwiftUI hands UIKit its
/// tabs again, and UIKit takes the open section off the screen and puts it back, without a word.
///
/// A plain view, which only sees itself put in the window: with a view controller there, the tab
/// bar didn't find Search's field when a link opened it, and left it under the title.
private struct ScreenWatcher: UIViewRepresentable {
    let action: () -> Void

    func makeUIView(context: Context) -> Watcher { Watcher() }

    func updateUIView(_ view: Watcher, context: Context) {
        view.action = action
    }

    final class Watcher: UIView {
        var action: () -> Void = {}

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { action() }
        }
    }
}

/// A tap anywhere, heard without taking the touch from whatever it lands on.
///
/// A SwiftUI tap gesture cancels the touches under it once it recognizes, and in a `List` or a
/// `Form` that cancelled the row's selection: with one across the whole tab view, no row in
/// Library or Settings could be opened, nor long-pressed. A UIKit recognizer can be told to
/// leave the touch alone, and to recognize alongside every other gesture.
private struct PassiveTap: UIGestureRecognizerRepresentable {
    /// When a finger last came down on the tabs, whatever it was on.
    @MainActor static var lastTouch: ContinuousClock.Instant?

    /// Where the tap landed, in the window's coordinates.
    let action: (CGPoint) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator()
    }

    func makeUIGestureRecognizer(context: Context) -> UITapGestureRecognizer {
        let recognizer = UITapGestureRecognizer()
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesEnded = false
        recognizer.delegate = context.coordinator
        return recognizer
    }

    func handleUIGestureRecognizerAction(_ recognizer: UITapGestureRecognizer, context: Context) {
        guard recognizer.state == .ended else { return }
        action(context.converter.location(in: .global))
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            PassiveTap.lastTouch = .now
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }
    }
}
#endif

#if os(iOS)
/// Whether the floating tab bar is minimized, read off the tab bar itself.
///
/// `tabBarMinimizeBehavior` decides when the tab bar minimizes and restores on rules of its own —
/// a flick upwards brings it back, a slow drag doesn't, not even all the way to the top — and no
/// API reports the outcome. The tab bar's views show it, though: minimizing reveals the button it
/// shrinks to, restoring reveals the full bar, and both happen as its animation starts; the one
/// it left is hidden once it gets there. A scroll that turns back halfway through the animation
/// sends the tab bar back without revealing anything, since both are still showing — but the
/// selection lens inside the full bar takes the shape it is heading for on that very frame.
/// Watching those three is what lets the docked player move with it.
///
/// They are UIKit's own views, found by class name. If an iOS update lays the tab bar out
/// differently, or the tab bar isn't along the bottom, `isMinimized()` answers `nil` and the
/// player falls back to following the scroll. Without the lens, a turn back halfway is only
/// caught once the tab bar gets there.
@MainActor
final class TabBarMinimizationWatcher {
    private let onChange: (Bool) -> Void
    private var minimized: Bool?
    /// The full bar and the button it minimizes to. They are rebuilt along with the tab view, so
    /// they are found again whenever they leave the window.
    private weak var fullBar: UIView?
    private weak var minimizedButton: UIView?
    /// The glass behind the selected tab, in the full bar. It shrinks to the minimized button's
    /// size as the tab bar starts minimizing, and grows back to the tab's as it starts restoring.
    private weak var lens: UIView?
    private var observations: [NSKeyValueObservation] = []
    /// Looking for the tab bar walks the whole window, so a search that came up empty waits a
    /// moment before it is tried again — `isMinimized()` is asked on every frame of a scroll.
    private var nextSearch = Date.distantPast

    init(onChange: @escaping (Bool) -> Void) {
        self.onChange = onChange
    }

    /// The tab bar's state, or `nil` when it can't be read.
    func isMinimized() -> Bool? {
        if fullBar?.window == nil || minimizedButton?.window == nil {
            attach()
        }
        return minimized
    }

    private func attach() {
        observations = []
        minimized = nil
        guard Date() >= nextSearch else { return }
        nextSearch = Date().addingTimeInterval(1)

        guard let tabBar = Self.bottomTabBar(),
              let fullBar = tabBar.subviews.first(where: { Self.isView($0, named: "_UITabBarItemPlatterView") }),
              let minimizedButton = tabBar.subviews.first(where: { Self.isView($0, named: "_UITabBarPlatterView") })
        else { return }

        self.fullBar = fullBar
        self.minimizedButton = minimizedButton
        lens = fullBar.subviews.first(where: { Self.isView($0, named: "_UILiquidLensView") })
        minimized = state(appearing: nil) ?? fullBar.isHidden
        observations = [
            minimizedButton.layer.observe(\.isHidden) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.refresh(appearing: true) }
            },
            fullBar.layer.observe(\.isHidden) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.refresh(appearing: false) }
            },
        ]
        if let lens {
            observations.append(lens.layer.observe(\.bounds) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.refresh(appearing: nil) }
            })
        }
    }

    /// `appearing` is the state whose view was just shown or hidden, if that is what changed:
    /// `true` for the minimized button, `false` for the full bar.
    private func refresh(appearing: Bool?) {
        guard let minimized = state(appearing: appearing), self.minimized != minimized else { return }
        self.minimized = minimized
        onChange(minimized)
    }

    /// Where the tab bar is, or is heading.
    private func state(appearing: Bool?) -> Bool? {
        guard let fullBar, let minimizedButton else { return nil }
        switch (fullBar.isHidden, minimizedButton.isHidden) {
        case (false, true): return false
        case (true, false): return true
        case (false, false):
            // On its way from one to the other, which may have just turned around. The lens only
            // counts here: when the tab bar is settled, it swells under the finger and moves
            // between tabs, which is no minimizing at all.
            if let lens, lens.superview === fullBar, !lens.isHidden {
                return lens.bounds.width < minimizedButton.bounds.width + 1
            }
            // Without the lens, the view that was just shown is where it is going.
            return appearing
        case (true, true):
            return nil
        }
    }

    /// The app's tab bar, if it runs along the bottom of its window — the only place it
    /// minimizes, and the only place the docked player sits beside it.
    private static func bottomTabBar() -> UITabBar? {
        for scene in UIApplication.shared.connectedScenes {
            guard let scene = scene as? UIWindowScene else { continue }
            for window in scene.windows {
                guard let tabBar = firstTabBar(in: window) else { continue }
                let frame = tabBar.convert(tabBar.bounds, to: window)
                if frame.maxY >= window.bounds.maxY - 1 { return tabBar }
            }
        }
        return nil
    }

    private static func firstTabBar(in view: UIView) -> UITabBar? {
        if let tabBar = view as? UITabBar { return tabBar }
        for subview in view.subviews {
            if let tabBar = firstTabBar(in: subview) { return tabBar }
        }
        return nil
    }

    private static func isView(_ view: UIView, named name: String) -> Bool {
        // Without the module prefix `NSStringFromClass` adds ("UIKit._UITabBarPlatterView").
        String(describing: type(of: view)) == name
    }
}
#endif

enum OnboardingProgress {
    static let startedKey = Preferences.Key.onboardingStarted.rawValue
    static let completedKey = Preferences.Key.onboardingCompleted.rawValue
}

#Preview {
    RootTabView()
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
}
