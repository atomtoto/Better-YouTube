import AVKit
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// The player's controls, drawn over the video: the same ones whichever player is behind it —
/// YouTube's embed or a downloaded file — and whether the video sits under the header or fills
/// the screen.
///
/// What YouTube's player offers is all here: play and pause, ten-second skips (also a double tap
/// on either half, as in the YouTube app, repeated taps counting up), a scrubber split into the
/// video's chapters, captions, Picture in Picture, full screen, and a settings menu with quality,
/// captions and their translation, audio track and speed. Holding the right half plays at double
/// speed while held.
///
/// While YouTube plays an ad or shows its end screen, its own layer is the one with something to
/// tap — skip, or one of its suggestions — so the controls step aside and let the taps through.
/// Full screen, the way out stays: without it, an iPad had no way back until the ad was over, and
/// none at all from the end screen.
///
/// A Mac gets the same controls laid out for a pointer and a keyboard: one bar of glass along the
/// bottom, shown while the pointer moves over the video; a click to play or pause and a double
/// click for full screen; and YouTube's keyboard shortcuts.
struct PlayerControlsOverlay: View {
    @ObservedObject var player: PlayerManager
    @ObservedObject var options: PlaybackOptions
    let isFullScreen: Bool
    /// True while a touch on the scrubber or a hold to speed up is in progress, so the player's
    /// pull-down leaves that touch alone.
    @Binding var locksCollapse: Bool
    /// Full screen, the video zoomed to fill the screen. A pinch out zooms it, a pinch in fits it
    /// back, as in the YouTube app.
    @Binding var fillsScreen: Bool
    /// How far the pinch under way has gone, which the video follows; nil between pinches.
    @Binding var pinchMagnification: CGFloat?
    /// How much the video is scaled up when it fills the screen.
    var fillZoom: CGFloat = 1
    /// Full screen, how far in from the sides the fitted picture starts: where a double tap's
    /// skip shows, and a Mac's controls sit.
    var horizontalInset: CGFloat = 0
    /// Full screen on a phone or an iPad, how far the title, the buttons and the progress bar
    /// stay from the sides of the screen.
    var fullScreenMargins = EdgeInsets()

    var showsActions = false
    var actionReveal: CGFloat = 0
    @State private var actionHeight: CGFloat = 0
    var toggleActions: () -> Void = {}

    #if os(iOS)
    @AppStorage(IPadPlayerControlsPreference.storageKey) private var usesMacControls = false
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    @ViewBuilder
    private var chrome: some View {
        #if os(macOS)
        desktopChrome
        #else
        if UIDevice.current.userInterfaceIdiom == .pad, usesMacControls, horizontalSizeClass == .regular {
            desktopChrome
        } else {
            touchChrome
        }
        #endif
    }

    @AppStorage(HoldToSpeedUpPreference.storageKey) private var holdsToSpeedUp = true
    @AppStorage(SkipIntervalPreference.backKey) private var storedSkipBack = SkipIntervalPreference.defaultSeconds
    @AppStorage(SkipIntervalPreference.forwardKey) private var storedSkipForward = SkipIntervalPreference.defaultSeconds
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @State private var isShown = true
    @State private var hideTask: Task<Void, Never>?
    /// Where the scrubber is being dragged to, while it is.
    @State private var scrubTime: Double?
    /// Set while the settings menu is open, which keeps the controls from hiding under it.
    @State private var isMenuOpen = false
    @State private var skipFeedback: SkipFeedback?
    /// The skips made one after another, which the pill adds up.
    @State private var skipRun: SkipRun?
    @GestureState private var isHolding = false
    @GestureState private var isPinching = false
    /// When a hold to speed up last ended. The finger lifting from it also ends a tap, which
    /// mustn't then hide or show the controls.
    @State private var holdEndedAt: Date?
    #if os(macOS)
    @FocusState private var hasKeyboardFocus: Bool
    /// The pointer is over the video.
    @State private var isHovering = false
    /// The pointer is over the control bar, which keeps the controls up while it is — as far as
    /// its last move over the bar says, and only until the bar moves from under it.
    @State private var isHoveringBar = false
    /// The play or pause a click just did, shown for a moment in the middle of the picture.
    @State private var playFeedback: PlayFeedback?
    #endif

    private var skipBack: Int { SkipIntervalPreference.valid(storedSkipBack) }
    private var skipForward: Int { SkipIntervalPreference.valid(storedSkipForward) }
    /// Not every device has Picture in Picture — the Simulator, for one — and a button that can
    /// only fail is better left out.
    private static let supportsPictureInPicture = AVPictureInPictureController.isPictureInPictureSupported()
    private static let hideDelay: Duration = .seconds(3)

    var body: some View {
        ZStack {
            touchSurface

            if isShown || actionReveal > 0, !options.showsYouTubeLayer {
                chrome
                    .transition(.opacity)
            }

            // Waiting for more of the video, with no button on screen to say so.
            if player.isBuffering, !isShown, !options.showsYouTubeLayer {
                ProgressView()
                    .controlSize(.large)
                    .tint(.white)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }

            if options.isSpeedingUp {
                speedBadge
                    .frame(maxHeight: .infinity, alignment: .top)
                    .padding(.top, 12)
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                    .allowsHitTesting(false)
            }

            if let skipFeedback {
                skipFeedbackView(skipFeedback)
                    .id(skipFeedback.id)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }

            #if os(macOS)
            if let playFeedback {
                playFeedbackView(playFeedback)
                    .id(playFeedback.id)
                    .transition(.opacity.combined(with: .scale(scale: 1.25)))
                    .allowsHitTesting(false)
            }
            #endif
        }
        .allowsHitTesting(!options.showsYouTubeLayer)
        // Over the layer that lets the taps through, so that this one button still takes its own.
        .overlay(alignment: .topLeading) {
            if isFullScreen, options.showsYouTubeLayer {
                exitFullScreenButton
                    .transition(.opacity)
            }
        }
        // White on the picture, whatever the app's appearance: glass and secondary text read as
        // they would in dark mode.
        .environment(\.colorScheme, .dark)
        .animation(.easeInOut(duration: 0.2), value: isShown)
        .animation(.easeInOut(duration: 0.2), value: options.showsYouTubeLayer)
        .animation(.easeInOut(duration: 0.2), value: player.isBuffering)
        .animation(.snappy, value: options.isSpeedingUp)
        #if os(macOS)
        .onContinuousHover { phase in
            switch phase {
            case .active:
                isHovering = true
                show()
            case .ended:
                isHovering = false
                scheduleHide(after: .milliseconds(600))
            }
        }
        // The keys go to the player while it is the thing in front — see `handleKey`.
        .focusable()
        .focused($hasKeyboardFocus)
        .focusEffectDisabled()
        .onKeyPress(phases: .down) { press in handleKey(press) }
        .onAppear { hasKeyboardFocus = true }
        #endif
        .onChange(of: player.isPlaying, initial: true) { _, playing in
            // Paused from somewhere else — the lock screen, headphones, leaving the app — the
            // controls come back to say so, as YouTube's do.
            if !playing { isShown = true }
            scheduleHide()
        }
        .onChange(of: isShown, initial: true) { _, shown in player.setControlsShown(shown) }
        .onChange(of: isHolding || scrubTime != nil, initial: true) { _, locked in
            locksCollapse = locked
        }
        .onChange(of: isHolding) { _, holding in
            if holding {
                // The picture is what a held finger wants to see, as in the YouTube app.
                hide()
                player.beginSpeedingUp()
            } else {
                holdEndedAt = .now
                player.endSpeedingUp()
            }
        }
        .onChange(of: isMenuOpen) { _, open in
            if open { hideTask?.cancel() } else { scheduleHide() }
        }
        .onChange(of: isPinching) { _, pinching in
            // A pinch cut short, without its fingers lifting, puts the video back as it was.
            guard !pinching, pinchMagnification != nil else { return }
            withAnimation(.snappy) { pinchMagnification = nil }
        }
        .onDisappear {
            pinchMagnification = nil
            locksCollapse = false
            hideTask?.cancel()
            player.endSpeedingUp()
            player.setControlsShown(false)
        }
    }

    // MARK: - Touches on the picture

    #if os(macOS)
    /// The picture on a Mac, as on YouTube's website: a click plays or pauses at once, a double
    /// click goes full screen — its two clicks playing and pausing back — and holding the button
    /// down plays at double speed until it is let go. Full screen, a pinch on the trackpad zooms
    /// the video to fill the screen or fits it back.
    private var touchSurface: some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { player.toggleFullScreen() }
            .simultaneousGesture(TapGesture().onEnded { click() })
            .simultaneousGesture(hold)
            .simultaneousGesture(zoom, including: isFullScreen ? .all : .subviews)
            .accessibilityHidden(true)
    }

    private func click() {
        hasKeyboardFocus = true
        // The button coming up at the end of a hold isn't a click.
        if isHolding || options.isSpeedingUp { return }
        if let holdEndedAt, Date.now.timeIntervalSince(holdEndedAt) < 0.5 { return }
        togglePlayPause(feedback: true)
    }
    #else
    /// The picture itself, in two halves: a tap shows or hides the controls, a double tap skips
    /// back on the left and forward on the right, and holding the right speeds up. Full screen,
    /// a pinch zooms the video to fill the screen or fits it back.
    ///
    /// The hold runs alongside the right half's taps. Made to go first, it kept a quick tap
    /// there from ever counting — which is why a tap on that side so often did nothing.
    private var touchSurface: some View {
        HStack(spacing: 0) {
            Color.clear
                .contentShape(Rectangle())
                .gesture(taps(skipping: -Double(skipBack)))
            Color.clear
                .contentShape(Rectangle())
                .gesture(taps(skipping: Double(skipForward)))
                .simultaneousGesture(hold)
        }
        .simultaneousGesture(zoom, including: isFullScreen ? .all : .subviews)
        .accessibilityHidden(true)
    }

    private func taps(skipping seconds: Double) -> some Gesture {
        TapGesture(count: 2)
            .onEnded { skip(by: seconds, feedback: true) }
            .exclusively(before: TapGesture().onEnded {
                if let holdEndedAt, Date.now.timeIntervalSince(holdEndedAt) < 0.5 { return }
                if isShown { hide() } else { show() }
            })
    }
    #endif

    /// The video follows the fingers, and when they lift settles on whichever of fitted and
    /// filled it is nearer — carried on a little by how fast they were going, so a quick flick
    /// is enough.
    private var zoom: some Gesture {
        MagnifyGesture()
            .updating($isPinching) { _, state, _ in state = true }
            .onChanged { value in
                guard fillZoom > 1.01 else { return }
                pinchMagnification = value.magnification
            }
            .onEnded { value in
                guard fillZoom > 1.01 else { return }
                let settled: CGFloat = fillsScreen ? fillZoom : 1
                let projected = settled * (value.magnification + value.velocity * 0.1)
                let fills = projected > (1 + fillZoom) / 2
                withAnimation(.snappy) {
                    fillsScreen = fills
                    pinchMagnification = nil
                }
            }
    }

    private var hold: some Gesture {
        LongPressGesture(minimumDuration: 0.4)
            .sequenced(before: DragGesture(minimumDistance: 0))
            .updating($isHolding) { value, state, _ in
                // A pinch isn't a hold, even with one of its fingers kept still.
                guard holdsToSpeedUp, !isPinching, case .second(true, _) = value else { return }
                state = true
            }
    }

    // MARK: - The controls

    /// The one control left over YouTube's own layer.
    private var exitFullScreenButton: some View {
        Button("Exit Full Screen", systemImage: "arrow.down.right.and.arrow.up.left") {
            player.toggleFullScreen()
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .foregroundStyle(.white)
        #if os(macOS)
        .help("Exit Full Screen")
        .padding(.leading, 32 + horizontalInset)
        .padding(.top, 24)
        #else
        .padding(.leading, fullScreenMargins.leading)
        .padding(.top, 16)
        #endif
    }

    #if os(iOS)
    private var touchChrome: some View {
        ZStack {
            // A dim over the picture, so white controls read on a white frame.
            Color.black.opacity(0.4)
                .allowsHitTesting(false)

            transport

            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 0)
                bottomBar
                actionShelf
            }
            .padding(.leading, isFullScreen ? fullScreenMargins.leading : 12)
            .padding(.trailing, isFullScreen ? fullScreenMargins.trailing : 12)
            .padding(.top, isFullScreen ? 16 : 8)
            .padding(.bottom, isFullScreen ? 18 : 2)
        }
    }

    private var topBar: some View {
        HStack(alignment: .top, spacing: 8) {
            if isFullScreen, let video = player.currentVideo {
                VStack(alignment: .leading, spacing: 2) {
                    Text(video.title)
                        .font(.headline)
                        .lineLimit(1)
                    Text(video.channelTitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
            }

            Spacer(minLength: 0)

            GlassEffectContainer {
                HStack(spacing: 8) {
                    if isFullScreen {
                        Button("Video Actions", systemImage: "ellipsis.circle", action: toggleActions)
                            .labelStyle(.iconOnly)
                    }
                    if !options.captions.isEmpty {
                        Button {
                            player.toggleCaptions()
                            scheduleHide()
                        } label: {
                            Image(systemName: options.caption == nil ? "captions.bubble" : "captions.bubble.fill")
                        }
                        .accessibilityLabel(options.caption == nil ? "Turn On Captions" : "Turn Off Captions")
                    }

                    if Self.supportsPictureInPicture {
                        Button {
                            player.startPictureInPicture()
                        } label: {
                            Image(systemName: "pip.enter")
                        }
                        .accessibilityLabel("Picture in Picture")
                    }

                    settingsMenu
                }
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .foregroundStyle(.white)
        }
    }

    /// Back, play or pause, forward — in the middle of the picture, as in every video player, and
    /// bigger full screen, where there is the room.
    private var transport: some View {
        GlassEffectContainer {
            HStack(spacing: isFullScreen ? 40 : 28) {
                Button {
                    skip(by: -Double(skipBack))
                } label: {
                    Image(systemName: "gobackward.\(skipBack)")
                        .font(isFullScreen ? .title : .title3)
                        .padding(isFullScreen ? 6 : 4)
                }
                .accessibilityLabel("Back \(skipBack) Seconds")

                Button {
                    player.togglePlayPause()
                    scheduleHide()
                } label: {
                    Group {
                        if player.isBuffering {
                            ProgressView()
                        } else {
                            Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                                .contentTransition(.symbolEffect(.replace))
                        }
                    }
                    .font(isFullScreen ? .largeTitle : .title)
                    .frame(width: isFullScreen ? 46 : 36, height: isFullScreen ? 46 : 36)
                    .padding(isFullScreen ? 10 : 8)
                }
                .accessibilityLabel(player.isPlaying ? "Pause" : "Play")

                Button {
                    skip(by: Double(skipForward))
                } label: {
                    Image(systemName: "goforward.\(skipForward)")
                        .font(isFullScreen ? .title : .title3)
                        .padding(isFullScreen ? 6 : 4)
                }
                .accessibilityLabel("Forward \(skipForward) Seconds")
            }
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .foregroundStyle(.white)
        .tint(.white)
    }

    private var bottomBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                PlayerTimeLabel(progress: player.progress, options: options, scrubTime: scrubTime)
                Spacer(minLength: 0)
                Button {
                    player.toggleFullScreen()
                } label: {
                    Image(systemName: isFullScreen
                          ? "arrow.down.right.and.arrow.up.left"
                          : "arrow.up.left.and.arrow.down.right")
                        .font(.body.weight(.semibold))
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .accessibilityLabel(isFullScreen ? "Exit Full Screen" : "Full Screen")
            }

            ChapterScrubber(
                progress: player.progress,
                chapters: options.chapters,
                scrubTime: $scrubTime,
                onSeek: { player.seek(to: $0) }
            )
        }
        .onChange(of: scrubTime == nil) { _, ended in
            if ended { scheduleHide() } else { hideTask?.cancel() }
        }
    }
    #endif

    /// A Mac's controls: the title up top while the video is full screen, and everything else in
    /// one bar of glass along the bottom, as in QuickTime Player and on YouTube's website.
    private var desktopChrome: some View {
        VStack(spacing: 0) {
            if isFullScreen, let video = player.currentVideo {
                VStack(alignment: .leading, spacing: 2) {
                    Text(video.title)
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                    Text(video.channelTitle)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .glassEffect(.regular, in: .rect(cornerRadius: 18))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 32 + horizontalInset)
                .padding(.top, 24)
                .allowsHitTesting(false)
            }

            Spacer(minLength: 0)

            VStack(spacing: 0) {
                controlBar
                actionShelf
            }
                .padding(.horizontal, (isFullScreen ? 32 : 10) + horizontalInset)
                .padding(.bottom, isFullScreen ? 28 : 10)
        }
    }

    @ViewBuilder
    private var actionShelf: some View {
        if isFullScreen, let video = player.currentVideo, showsActions || actionReveal > 0 {
            let model = VideoDetailViewModel.forVideo(video)
            HStack(spacing: 8) {
                PlayerActionRow(viewModel: model, extendsToEdges: false)
                Button("Close", systemImage: "xmark", action: toggleActions)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
            }
            .padding(8)
            .clipShape(.rect(cornerRadius: 20))
            .glassEffect(.regular, in: .rect(cornerRadius: 20))
            .padding(.top, 8)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { actionHeight = $0 }
            .frame(height: actionHeight * actionReveal, alignment: .bottom)
            .clipped()
            .opacity(actionReveal)
            .allowsHitTesting(showsActions)
            .accessibilityHidden(!showsActions)
            .task(id: showsActions) { if showsActions { await model.loadAll() } }
        }
    }

    private var controlBar: some View {
        VStack(spacing: 0) {
            ChapterScrubber(
                progress: player.progress,
                chapters: options.chapters,
                scrubTime: $scrubTime,
                onSeek: { player.seek(to: $0) }
            )

            HStack(spacing: 2) {
                barButton("gobackward.\(skipBack)", "Back \(skipBack) Seconds") {
                    skip(by: -Double(skipBack), feedback: true)
                }

                Button {
                    togglePlayPause(feedback: false)
                } label: {
                    Group {
                        if player.isBuffering {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                                .contentTransition(.symbolEffect(.replace))
                        }
                    }
                    .font(.title2)
                    .frame(width: max(38, barControlSize), height: barControlSize)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(player.isPlaying ? "Pause" : "Play")
                .accessibilityLabel(player.isPlaying ? "Pause" : "Play")

                barButton("goforward.\(skipForward)", "Forward \(skipForward) Seconds") {
                    skip(by: Double(skipForward), feedback: true)
                }

                PlayerTimeLabel(progress: player.progress, options: options, scrubTime: scrubTime)
                    .padding(.leading, 8)

                Spacer(minLength: 12)

                if isFullScreen {
                    barButton("ellipsis.circle", "Video Actions", action: toggleActions)
                }
                if !options.captions.isEmpty {
                    barButton(options.caption == nil ? "captions.bubble" : "captions.bubble.fill",
                              options.caption == nil ? "Turn On Captions" : "Turn Off Captions") {
                        player.toggleCaptions()
                    }
                }

                if Self.supportsPictureInPicture {
                    barButton("pip.enter", "Picture in Picture") {
                        player.startPictureInPicture()
                    }
                }

                settingsMenu
                    #if os(macOS)
                    .menuStyle(.button)
                    #endif
                    .buttonStyle(.plain)
                    .font(.title3)
                    .frame(width: barControlSize, height: barControlSize)
                    .help("Settings")

                barButton(isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                          isFullScreen ? "Exit Full Screen" : "Full Screen") {
                    player.toggleFullScreen()
                }
            }
            .foregroundStyle(.white)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .frame(maxWidth: 880)
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
        // Clicks between the buttons stay on the bar rather than pausing the video under it.
        .contentShape(.rect(cornerRadius: 22))
        #if os(macOS)
        // Hovering is only heard of when the pointer moves. When the bar is what moves — to the
        // bottom of the screen as the video goes full screen, after a click on its own button,
        // or up for the actions — the pointer is left over the picture while the bar still
        // counts as under it, and the controls stayed up until the mouse was touched again. So
        // the bar is held up by the pointer's last move over it, and only until it moves itself.
        .onContinuousHover { phase in
            switch phase {
            case .active:
                guard !isHoveringBar else { return }
                isHoveringBar = true
                hideTask?.cancel()
            case .ended:
                isHoveringBar = false
                scheduleHide()
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { _ in
            guard isHoveringBar else { return }
            isHoveringBar = false
            scheduleHide()
        }
        .onDisappear { isHoveringBar = false }
        #endif
        .onChange(of: scrubTime == nil) { _, ended in
            if ended { scheduleHide() } else { hideTask?.cancel() }
        }
    }

    private var barControlSize: CGFloat {
        #if os(iOS)
        44
        #else
        34
        #endif
    }

    private func barButton(_ symbol: String, _ label: LocalizedStringKey,
                           action: @escaping () -> Void) -> some View {
        Button {
            action()
            show()
        } label: {
            Image(systemName: symbol)
                .font(.title3)
                .frame(width: barControlSize, height: barControlSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }

    private func togglePlayPause(feedback: Bool) {
        player.togglePlayPause()
        show()
        #if os(macOS)
        guard feedback else { return }
        let shown = PlayFeedback(isPlaying: player.isPlaying)
        withAnimation(.easeOut(duration: 0.12)) { playFeedback = shown }
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            guard playFeedback?.id == shown.id else { return }
            withAnimation(.easeIn(duration: 0.3)) { playFeedback = nil }
        }
        #endif
    }

    #if os(macOS)
    /// YouTube's keyboard shortcuts, for as long as the player is the thing in front: Space or K
    /// plays and pauses, the arrows or J and L skip, F goes full screen and Esc comes back out,
    /// C turns captions on or off, and a digit jumps to that tenth of the video. Anything with ⌘,
    /// ⌃ or ⌥ is left to the menus.
    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        guard press.modifiers.isDisjoint(with: [.command, .control, .option]) else { return .ignored }
        switch press.key {
        case .space:
            togglePlayPause(feedback: true)
        case .leftArrow:
            skip(by: -Double(skipBack), feedback: true)
        case .rightArrow:
            skip(by: Double(skipForward), feedback: true)
        case .escape:
            guard isFullScreen else { return .ignored }
            if showsActions { toggleActions() } else { player.toggleFullScreen() }
        default:
            switch press.characters.lowercased() {
            case "k":
                togglePlayPause(feedback: true)
            case "j":
                skip(by: -Double(skipBack), feedback: true)
            case "l":
                skip(by: Double(skipForward), feedback: true)
            case "f":
                player.toggleFullScreen()
            case "c":
                guard !options.captions.isEmpty else { return .ignored }
                player.toggleCaptions()
            case let digit where digit.count == 1 && digit.first?.isWholeNumber == true:
                guard let tenth = digit.first?.wholeNumberValue, player.progress.duration > 0 else { return .ignored }
                player.seek(to: player.progress.duration * Double(tenth) / 10)
                show()
            default:
                return .ignored
            }
        }
        return .handled
    }
    #endif

    // MARK: - Settings

    /// YouTube's gear menu, in the system's own menu: each setting a submenu that shows what is
    /// chosen and ticks it.
    private var settingsMenu: some View {
        Menu {
            Group {
                if !options.qualities.isEmpty {
                    Picker(selection: Binding(get: { options.quality }, set: { player.setQuality($0) })) {
                        Text(automaticQualityTitle).tag(PlaybackOptions.automaticQuality)
                        ForEach(options.qualities) { quality in
                            Text(quality.title).tag(quality.id)
                        }
                    } label: {
                        Label("Quality", systemImage: "slider.horizontal.3")
                        Text(qualityTitle)
                    }
                    .pickerStyle(.menu)
                }

                if !options.captions.isEmpty {
                    Menu {
                        Picker("Captions", selection: Binding(
                            get: { options.caption },
                            set: { player.setCaptions($0) }
                        )) {
                            Text("Off").tag(String?.none)
                            ForEach(options.captions) { track in
                                Text(track.title).tag(Optional(track.id))
                            }
                        }
                        .pickerStyle(.inline)

                        if !options.translations.isEmpty {
                            Picker(selection: Binding(
                                get: { options.translation },
                                set: { player.setCaptions(options.caption, translation: $0) }
                            )) {
                                Text("Off").tag(String?.none)
                                ForEach(options.translations) { language in
                                    Text(language.title).tag(Optional(language.id))
                                }
                            } label: {
                                Label("Auto-Translate", systemImage: "translate")
                                if let translation = translationTitle { Text(translation) }
                            }
                            .pickerStyle(.menu)
                        }
                    } label: {
                        Label("Captions", systemImage: "captions.bubble")
                        Text(captionTitle)
                    }
                }

                if !options.audioTracks.isEmpty {
                    Picker(selection: Binding(
                        get: { options.audioTrack ?? "" },
                        set: { player.setAudioTrack($0) }
                    )) {
                        ForEach(options.audioTracks) { track in
                            Text(track.title).tag(track.id)
                        }
                    } label: {
                        Label("Audio Track", systemImage: "waveform")
                        if let title = audioTrackTitle { Text(title) }
                    }
                    .pickerStyle(.menu)
                }

                Picker(selection: Binding(get: { options.rate }, set: { player.setRate($0) })) {
                    ForEach(options.rates, id: \.self) { rate in
                        Text(Self.rateTitle(rate)).tag(rate)
                    }
                } label: {
                    Label("Playback Speed", systemImage: "gauge.with.dots.needle.67percent")
                    Text(Self.rateTitle(options.rate))
                }
                .pickerStyle(.menu)
            }
            .onAppear { isMenuOpen = true }
            .onDisappear { isMenuOpen = false }
        } label: {
            Image(systemName: "gearshape.fill")
        }
        .menuIndicator(.hidden)
        .accessibilityLabel("Settings")
    }

    private var automaticQualityTitle: String {
        guard options.quality == PlaybackOptions.automaticQuality,
              let playing = options.playingQualityLabel else { return String(localized: "Auto") }
        return String(localized: "Auto (\(playing))")
    }

    private var qualityTitle: String {
        if options.quality == PlaybackOptions.automaticQuality { return automaticQualityTitle }
        return options.qualities.first { $0.id == options.quality }?.title ?? automaticQualityTitle
    }

    private var captionTitle: String {
        guard let caption = options.caption,
              let track = options.captions.first(where: { $0.id == caption }) else {
            return String(localized: "Off")
        }
        if let translation = translationTitle { return "\(track.title) → \(translation)" }
        return track.title
    }

    private var translationTitle: String? {
        guard let translation = options.translation else { return nil }
        return options.translations.first { $0.id == translation }?.title ?? translation
    }

    private var audioTrackTitle: String? {
        options.audioTracks.first { $0.id == options.audioTrack }?.title
    }

    /// "Normal" at 1×, as YouTube says it; the factor otherwise — "1.5×".
    static func rateTitle(_ rate: Double) -> String {
        rate == 1 ? String(localized: "Normal", comment: "Playback speed of 1×") : "\(rate.formatted(.number))×"
    }

    // MARK: - Feedback

    private var speedBadge: some View {
        Label {
            Text(verbatim: "\(HoldToSpeedUpPreference.rate.formatted(.number))×")
        } icon: {
            Image(systemName: "forward.fill")
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .glassEffect(.regular, in: Capsule())
        .accessibilityLabel("Playing at Double Speed")
    }

    #if os(macOS)
    private func playFeedbackView(_ feedback: PlayFeedback) -> some View {
        Image(systemName: feedback.isPlaying ? "play.fill" : "pause.fill")
            .font(.largeTitle)
            .foregroundStyle(.white)
            .frame(width: 72, height: 72)
            .glassEffect(.regular, in: Circle())
            .accessibilityHidden(true)
    }
    #endif

    private func skipFeedbackView(_ feedback: SkipFeedback) -> some View {
        HStack {
            if feedback.seconds > 0 { Spacer() }
            Label {
                Text(verbatim: "\(Int(abs(feedback.seconds).rounded())) s")
            } icon: {
                Image(systemName: feedback.seconds > 0 ? "forward.fill" : "backward.fill")
            }
            .labelStyle(.titleAndIcon)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: Capsule())
            .padding(.horizontal, 32 + horizontalInset)
            if feedback.seconds < 0 { Spacer() }
        }
    }

    // MARK: - Showing and hiding

    private func skip(by seconds: Double, feedback: Bool = false) {
        let position = player.progress.currentTime
        player.seek(to: position + seconds)
        scheduleHide()
        guard feedback else { return }
        // Skips made one after another add up on the pill, as on YouTube: tapping the right edge
        // three times shows "30 s".
        let run = SkipRun(
            continuing: skipRun,
            skipping: seconds,
            from: position,
            at: .now,
            duration: player.progress.duration
        )
        skipRun = run
        // Already at that end of the video: nothing was skipped, so there is nothing to show.
        guard Int(abs(run.seconds).rounded()) != 0 else { return }
        let shown = SkipFeedback(seconds: run.seconds)
        withAnimation(.easeOut(duration: 0.15)) { skipFeedback = shown }
        Task {
            try? await Task.sleep(for: .milliseconds(700))
            guard skipFeedback?.id == shown.id else { return }
            withAnimation(.easeIn(duration: 0.25)) { skipFeedback = nil }
        }
    }

    private func show() {
        isShown = true
        scheduleHide()
    }

    private func hide() {
        hideTask?.cancel()
        isShown = false
    }

    /// Playing, the controls get out of the way after a few seconds untouched. Paused, they stay —
    /// and they always stay for VoiceOver, which has to be able to find them.
    private func scheduleHide(after delay: Duration = Self.hideDelay) {
        hideTask?.cancel()
        guard player.isPlaying, !voiceOverEnabled, !isMenuOpen, scrubTime == nil else { return }
        #if os(macOS)
        guard !isHoveringBar else { return }
        #endif
        hideTask = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            isShown = false
            #if os(macOS)
            // The pointer goes with the controls, as in every video player, until it moves.
            if isHovering { NSCursor.setHiddenUntilMouseMoves(true) }
            #endif
        }
    }
}

/// A double tap's "10 s", shown on the side it skipped towards. Repeated skips the same way make
/// the pill count up — "20 s", "30 s" — as YouTube's does.
private struct SkipFeedback: Equatable {
    let id = UUID()
    let seconds: Double
}

/// The skips made one after another, which add up: a second tap on the same side skips another
/// interval and the pill says "20 s". The run starts over once the taps stop for a moment, or turn
/// the other way.
struct SkipRun: Equatable {
    /// How long the taps have to stop for the next one to start a run of its own.
    static let pause: TimeInterval = 1

    /// Where the video was when the run began. Its total never goes past either end from there.
    private(set) var start: Double
    /// How far the run has skipped so far.
    private(set) var seconds: Double
    private(set) var lastAt: Date

    /// The run `seconds` belongs to: the one under way when it carries it on, a new one otherwise.
    init(continuing previous: SkipRun?, skipping seconds: Double, from position: Double, at now: Date, duration: Double) {
        let carriesOn = previous.map { run in
            now.timeIntervalSince(run.lastAt) < Self.pause
                && (run.seconds > 0) == (seconds > 0)
                // A video swapped in for the one the run started on starts a run of its own.
                && (duration <= 0 || run.start <= duration)
        } ?? false
        let previous = carriesOn ? previous : nil
        let start = previous?.start ?? position
        let total = (previous?.seconds ?? 0) + seconds
        self.start = start
        self.lastAt = now
        // A skip the video has no room for counts for nothing, so the pill stops at the ends.
        if total > 0 {
            self.seconds = duration > 0 ? min(total, max(0, duration - start)) : total
        } else {
            self.seconds = max(total, -start)
        }
    }
}

#if os(macOS)
/// A click's play or pause, shown for a moment in the middle of the picture.
private struct PlayFeedback: Equatable {
    let id = UUID()
    let isPlaying: Bool
}
#endif

// MARK: - Time and scrubber

/// "1:23 / 10:00", and the chapter playing, as YouTube shows them. Observes the position on its
/// own, so the rest of the controls don't redraw four times a second.
private struct PlayerTimeLabel: View {
    @ObservedObject var progress: PlaybackProgress
    @ObservedObject var options: PlaybackOptions
    let scrubTime: Double?

    var body: some View {
        let time = scrubTime ?? progress.currentTime
        HStack(spacing: 6) {
            Text(verbatim: "\(PlaybackTimeFormatter.string(time)) / \(PlaybackTimeFormatter.string(progress.duration))")
                .monospacedDigit()
            if let chapter = options.chapter(at: time), !chapter.title.isEmpty {
                Text(verbatim: "·")
                    .foregroundStyle(.secondary)
                Text(chapter.title)
                    .lineLimit(1)
            }
        }
        #if os(macOS)
        .font(.callout.weight(.medium))
        #else
        .font(.footnote.weight(.medium))
        #endif
        .foregroundStyle(.white)
        .accessibilityElement(children: .combine)
    }
}

/// The progress bar, split into the video's chapters the way YouTube's is.
///
/// A custom control because a `Slider` can't draw segments; to VoiceOver it *is* a slider, through
/// its accessibility representation, and adjusting it seeks as dragging does.
private struct ChapterScrubber: View {
    @ObservedObject var progress: PlaybackProgress
    let chapters: [VideoChapter]
    @Binding var scrubTime: Double?
    let onSeek: (Double) -> Void
    #if os(macOS)
    /// Where the pointer is over the bar, as a fraction of it: the time and chapter there are
    /// shown above it, as on YouTube's website.
    @State private var hoverFraction: Double?
    #endif

    private static let gap: CGFloat = 2

    var body: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            let duration = progress.duration
            let time = scrubTime ?? progress.currentTime
            let fraction = duration > 0 ? min(1, max(0, time / duration)) : 0
            let isScrubbing = scrubTime != nil
            let pointedTime = pointedFraction.map { $0 * duration }
            let isPointing = pointedTime != nil
            let thumbSize: CGFloat = isScrubbing ? 28 : (isPointing ? 14 : 12)

            ZStack(alignment: .leading) {
                HStack(spacing: Self.gap) {
                    ForEach(segments(duration: duration), id: \.start) { segment in
                        segmentBar(segment, fraction: fraction, duration: duration,
                                   highlighted: (isScrubbing && segment.contains(time))
                                       || (pointedTime.map(segment.contains) ?? false))
                            .frame(width: max(0, segment.width(in: width, duration: duration, gap: Self.gap)))
                    }
                }
                .frame(height: isScrubbing || isPointing ? 6 : 4)

                // A plain dot at rest; held, it grows into a glass lens over the bar.
                Circle()
                    .fill(.tint.opacity(isScrubbing ? 0 : 1))
                    .glassEffect(isScrubbing ? .regular.tint(.red) : .identity, in: Circle())
                    .frame(width: thumbSize, height: thumbSize)
                    .offset(x: fraction * width - thumbSize / 2)
            }
            .frame(maxHeight: .infinity)
            #if os(macOS)
            .overlay(alignment: .topLeading) {
                if let hoverFraction, !isScrubbing, duration > 0 {
                    hoverLabel(time: hoverFraction * duration)
                        .fixedSize()
                        .transition(.opacity.combined(with: .scale(scale: 0.92)))
                        .position(x: min(max(hoverFraction * width, 48), max(width - 48, 48)), y: -16)
                        .allowsHitTesting(false)
                }
            }
            .onContinuousHover { phase in
                switch phase {
                case .active(let location): hoverFraction = min(1, max(0, location.x / width))
                case .ended: hoverFraction = nil
                }
            }
            #endif
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard duration > 0 else { return }
                        scrubTime = min(1, max(0, value.location.x / width)) * duration
                    }
                    .onEnded { value in
                        guard duration > 0 else { return }
                        onSeek(min(1, max(0, value.location.x / width)) * duration)
                        scrubTime = nil
                    }
            )
            .animation(.snappy(duration: 0.2), value: isScrubbing)
            // The pointer arriving thickens the bar and pops up the time above it, as YouTube's does.
            .animation(.easeOut(duration: 0.15), value: isPointing)
        }
        .frame(height: 28)
        .accessibilityRepresentation {
            Slider(
                value: Binding(get: { progress.currentTime }, set: { onSeek($0) }),
                in: 0...max(progress.duration, 1)
            ) {
                Text("Playback Position")
            }
            .accessibilityValue(Text(verbatim: PlaybackTimeFormatter.string(progress.currentTime)))
        }
    }

    /// Where the pointer is, while it is over the bar — a Mac's only.
    private var pointedFraction: Double? {
        #if os(macOS)
        hoverFraction
        #else
        nil
        #endif
    }

    #if os(macOS)
    private func hoverLabel(time: Double) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: PlaybackTimeFormatter.string(time))
                .monospacedDigit()
            if let chapter = chapters.last(where: { $0.start <= time }), !chapter.title.isEmpty {
                Text(chapter.title)
                    .lineLimit(1)
                    .frame(maxWidth: 220)
            }
        }
        .font(.callout.weight(.medium))
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .glassEffect(.regular, in: Capsule())
    }
    #endif

    private struct Segment {
        let start: Double
        let end: Double

        func contains(_ time: Double) -> Bool { time >= start && time < end }

        func width(in total: CGFloat, duration: Double, gap: CGFloat) -> CGFloat {
            guard duration > 0 else { return total }
            return total * CGFloat((end - start) / duration) - gap
        }
    }

    /// One segment per chapter, or a single one for the whole video.
    private func segments(duration: Double) -> [Segment] {
        let starts = chapters.map(\.start).filter { $0 < duration }
        guard duration > 0, starts.count > 1 else { return [Segment(start: 0, end: max(duration, 1))] }
        return starts.enumerated().map { index, start in
            Segment(start: start, end: index + 1 < starts.count ? starts[index + 1] : duration)
        }
    }

    private func segmentBar(_ segment: Segment, fraction: Double, duration: Double, highlighted: Bool) -> some View {
        let played = duration > 0
            ? min(1, max(0, (fraction * duration - segment.start) / (segment.end - segment.start)))
            : 0
        return GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(highlighted ? 0.55 : 0.35))
                Capsule().fill(.tint)
                    .frame(width: proxy.size.width * played)
            }
        }
        .scaleEffect(y: highlighted ? 1.4 : 1)
    }
}
