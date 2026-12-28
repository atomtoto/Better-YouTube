import SwiftUI

/// Everything below the video in the expanded player: title, actions, channel, description,
/// chapters, the up-next queue and comments.
struct PlayerDetailsView: View {
    let video: Video
    /// Set on a wide iPad, where the details stand in two columns rather than one under the
    /// video: the video's own column carries on below it with the title, actions and
    /// description, and the column beside it holds what's next and the comments.
    var sideBySide: SideBySide? = nil

    /// The video's column, which the video surface fills from the top.
    struct SideBySide: Equatable {
        let videoWidth: CGFloat
        let videoHeight: CGFloat
    }

    @EnvironmentObject private var player: PlayerManager
    @EnvironmentObject private var router: AppRouter
    @StateObject private var viewModel: VideoDetailViewModel
    @State private var isDescriptionExpanded = false
    @State private var newCommentText = ""
    @State private var showsComments = false
    @State private var showsChapters = false
    // What the native haptics below are keyed to: each tap moves its counter once.
    @State private var channelTaps = 0
    @State private var seeks = 0
    @State private var commentPosts = 0

    init(video: Video, sideBySide: SideBySide? = nil) {
        self.video = video
        self.sideBySide = sideBySide
        _viewModel = StateObject(wrappedValue: VideoDetailViewModel.forVideo(video))
    }

    /// Prefer the enriched copy (view/like counts, full description) once it arrives.
    private var displayed: Video { viewModel.video }

    private var canPostComment: Bool {
        !newCommentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        Group {
            #if os(macOS)
            detailsContent
            #else
            if let sideBySide {
                columns(sideBySide)
            } else {
                ScrollView {
                    detailsContent
                }
                .scrollIndicators(.hidden)
            }
            #endif
        }
        .environment(\.openURL, linkAction)
        .sensoryFeedback(.selection, trigger: seeks)
        .sensoryFeedback(.impact(weight: .light), trigger: channelTaps)
        .sensoryFeedback(.impact(weight: .light), trigger: isDescriptionExpanded)
        .sensoryFeedback(.impact(weight: .medium), trigger: commentPosts)
        .task { await viewModel.loadAll() }
        .sheet(isPresented: $showsChapters) {
            NavigationStack {
                ChapterList(options: player.options, progress: player.progress,
                            isPlaying: player.isPlaying) { chapter in
                    seek(to: chapter.start)
                }
                .navigationTitle("Chapters")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showsChapters = false }
                    }
                }
            }
            #if os(macOS)
            .frame(minWidth: 420, minHeight: 480)
            #endif
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        #if os(iOS)
        .sheet(isPresented: $showsComments) {
            NavigationStack {
                ScrollView {
                    commentsSection
                        .padding(Theme.Spacing.gutter)
                }
                .environment(\.openURL, linkAction)
                .navigationTitle("Comments")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showsComments = false }
                    }
                }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        #endif
    }

    private var detailsContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            aboutVideo

            #if os(macOS)
            commentsSection
            #else
            commentsPreview
            #endif

            if !player.upNext.isEmpty {
                upNextSection
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Theme.Spacing.gutter)
        .padding(.top, 16)
        .padding(.bottom, 40)
    }

    #if os(iOS)
    /// The iPad's two columns. Each scrolls on its own, as in the YouTube app: the video stays
    /// put above its column, and the comments run on beside it.
    private func columns(_ layout: SideBySide) -> some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(spacing: 0) {
                // The video shows through this gap; touches must reach it.
                Color.clear
                    .frame(height: layout.videoHeight)
                    .allowsHitTesting(false)

                ScrollView {
                    aboutVideo
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, Theme.Spacing.gutter)
                        .padding(.top, 16)
                        .padding(.bottom, 40)
                }
                .scrollIndicators(.hidden)
            }
            .frame(width: layout.videoWidth)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if !player.upNext.isEmpty {
                        upNextSection
                    }
                    commentsSection
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Theme.Spacing.gutter)
                .padding(.top, 16)
                .padding(.bottom, 40)
            }
            .scrollIndicators(.hidden)
        }
    }
    #endif

    /// The video itself: any problem playing it, its title, what you can do with it, its
    /// channel and its description.
    @ViewBuilder
    private var aboutVideo: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let issue = player.issue {
                playbackIssueBanner(issue)
            }

            // The sound going quiet in the background is the one thing about it the listener
            // can't see for themselves: it happened with the screen off.
            if let backgroundIssue = player.backgroundPlaybackIssue {
                Label(backgroundIssue, systemImage: "speaker.slash.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if player.isLocal {
                Label("Playing from your downloads", systemImage: "arrow.down.circle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(displayed.title)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)

                Text(metadataLine)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            PlayerActionRow(viewModel: viewModel)
            // A video opened from a link before the Data API could be asked has no channel ID,
            // and a row leading to a channel page that can't load is worse than none.
            if !displayed.channelId.isEmpty {
                channelRow
            }

            if !displayed.description.isEmpty {
                descriptionCard
            }

            // Chapters belong to the video playing, which is the one these details are for.
            if player.currentVideo?.id == video.id {
                ChaptersCard(options: player.options, progress: player.progress) {
                    showsChapters = true
                }
            }
        }
    }

    /// Surfaces what actually went wrong rather than leaving a silent black player.
    private func playbackIssueBanner(_ issue: PlaybackIssue) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("This video didn't start", systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)

            Text(Self.explanation(for: issue))
                .font(.footnote)
                .foregroundStyle(.secondary)

            Text(Self.detail(for: issue, videoId: displayed.id))
                .font(.caption2.monospaced())
                .foregroundStyle(.tertiary)
                .textSelection(.enabled)

            if let url = displayed.watchURL {
                Link("Open in YouTube", destination: url)
                    .font(.subheadline.weight(.semibold))
                    // Out of the app, to the YouTube app or the browser. The details' own link
                    // handling keeps YouTube links in the app, and took this one — the video on
                    // screen — for a jump back to its start, so the button seemed to do nothing.
                    .environment(\.openURL, OpenURLAction { _ in .systemAction })
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .cardBackground()
    }

    private static func explanation(for issue: PlaybackIssue) -> String {
        switch issue {
        case .playerError(let code):
            switch code {
            case 2: return String(localized: "YouTube rejected the video ID.")
            case 5: return String(localized: "The video can't play in this HTML5 player.")
            case 100: return String(localized: "The video was removed or made private.")
            case 101, 150: return String(localized: "The channel doesn't allow this video to play outside YouTube.")
            default: return String(localized: "YouTube's player refused to start this video.")
            }
        case .loadFailed:
            return String(localized: "The player page couldn't load — check the network connection.")
        case .noResponse:
            return String(localized: "The player page loaded but never started. This is a bug in the app, not in the video.")
        }
    }

    private static func detail(for issue: PlaybackIssue, videoId: String) -> String {
        switch issue {
        case .playerError(let code):
            return String(localized: "player error \(code) · video \(videoId)")
        case .loadFailed(let message):
            return String(localized: "load failed: \(message) · video \(videoId)")
        case .noResponse:
            return String(localized: "no handshake after 8s · video \(videoId)")
        }
    }

    private var metadataLine: String {
        var parts: [String] = []
        // Without a channel row to name it, the channel goes here.
        if displayed.channelId.isEmpty, !displayed.channelTitle.isEmpty {
            parts.append(displayed.channelTitle)
        }
        if let views = displayed.viewCount {
            parts.append(CountFormatter.views(views))
        }
        if let date = displayed.publishedAt {
            parts.append(RelativeDateFormatter.string(from: date))
        }
        return parts.joined(separator: " · ")
    }

    private var channelRow: some View {
        Button {
            channelTaps += 1
            // Leaving the player for a channel: shrink rather than stop, like the YouTube app.
            player.collapse()
            router.selectedTab = .home
            router.homePath.append(
                viewModel.channel ?? Channel(
                    id: displayed.channelId,
                    title: displayed.channelTitle,
                    description: "",
                    thumbnailURL: viewModel.channelAvatarURL
                )
            )
        } label: {
            HStack(spacing: 12) {
                AvatarView(url: viewModel.channel?.thumbnailURL ?? viewModel.channelAvatarURL, size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(displayed.channelTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    if let subs = viewModel.channel?.subscriberCount {
                        Text(CountFormatter.subscribers(subs))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("View channel")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(12)
            .cardBackground()
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .modifier(PlayerChannelActions(channelId: displayed.channelId, channelTitle: displayed.channelTitle))
        .id(displayed.channelId)
    }

    /// Taps on a link in the description or a comment. A timestamp seeks this video, a YouTube
    /// link opens in the app — a video in the player, a channel or playlist in Home — and any
    /// other link goes to the browser as it always did.
    private var linkAction: OpenURLAction {
        OpenURLAction { url in
            if let seconds = RichText.seekTime(in: url) {
                seek(to: seconds)
                return .handled
            }
            guard let link = YouTubeLink(url: url) else { return .systemAction }
            switch link {
            case .video(let id, let start) where id == video.id:
                seek(to: start ?? 0)
            case .video(let id, let start):
                showsComments = false
                showsChapters = false
                Task { await player.open(videoId: id, startTime: start) }
            default:
                showsComments = false
                showsChapters = false
                Task { await router.follow(link) }
            }
            return .handled
        }
    }

    /// Jumps to a moment of the video on screen, and plays from there — what tapping a chapter
    /// does everywhere else. The comments and chapters sheets step aside so the jump can be seen.
    private func seek(to seconds: TimeInterval) {
        guard player.currentVideo?.id == video.id else { return }
        seeks += 1
        showsComments = false
        showsChapters = false
        player.seek(to: seconds)
        if !player.isPlaying { player.resume() }
    }

    private var descriptionCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(RichText.attributed(displayed.description))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(isDescriptionExpanded ? nil : 3)
                .fixedSize(horizontal: false, vertical: true)

            Button(isDescriptionExpanded ? "Show Less" : "Show More") {
                withAnimation(.easeInOut(duration: 0.2)) { isDescriptionExpanded.toggle() }
            }
            .font(.caption.weight(.semibold))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .cardBackground()
    }

    private var upNextSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Up Next")
                .font(.title3.bold())

            ForEach(player.upNext.prefix(10)) { video in
                Button {
                    let index = player.upNext.firstIndex(of: video) ?? 0
                    player.play(video, upNext: Array(player.upNext.dropFirst(index + 1)))
                } label: {
                    VideoRowView(video: video)
                }
                .buttonStyle(.plain)
                .videoContextMenu(video)
            }
        }
    }

    private var commentsPreview: some View {
        Button { showsComments = true } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Comments")
                        .font(.title3.bold())
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                if let comment = viewModel.comments.first {
                    HStack(alignment: .top, spacing: 10) {
                        AvatarView(url: comment.authorAvatarURL, size: 28)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(comment.authorName)
                                .font(.caption.weight(.semibold))
                            Text(comment.text)
                                .font(.footnote)
                                .lineLimit(2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                } else if viewModel.isLoadingComments {
                    ProgressView().controlSize(.small)
                } else {
                    Text(viewModel.commentsError ?? String(localized: "No comments yet."))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .cardBackground()
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens all comments")
    }

    private var commentsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            #if os(macOS)
            Text("Comments")
                .font(.title3.bold())
            #endif

            HStack(alignment: .center, spacing: 8) {
                TextField("Add a comment", text: $newCommentText, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...4)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color.appSecondaryBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .onSubmit { postComment() }

                SendButton(canSend: canPostComment, isSending: viewModel.isPostingComment, diameter: 38, action: postComment)
                    .accessibilityLabel("Post comment")
            }

            if let error = viewModel.commentActionError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Picker("Sort Comments", selection: Binding(
                get: { viewModel.commentOrder },
                set: { viewModel.setCommentOrder($0) }
            )) {
                Text("Top").tag(CommentOrder.relevance)
                Text("Newest").tag(CommentOrder.time)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if viewModel.isLoadingComments {
                ProgressView().frame(maxWidth: .infinity)
            } else if let error = viewModel.commentsError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if viewModel.comments.isEmpty {
                Text("No comments yet.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(viewModel.comments) { comment in
                    CommentRowView(
                        comment: comment,
                        viewModel: viewModel
                    )
                }

                if viewModel.canLoadMoreComments {
                    moreComments
                }
            }
        }
    }

    /// Asked for rather than scrolled into: the comments sit in a plain stack, which would
    /// otherwise fetch every page of a long thread the moment it appeared.
    private var moreComments: some View {
        VStack(spacing: 8) {
            Button {
                Task { await viewModel.loadMoreComments() }
            } label: {
                if viewModel.isLoadingMoreComments {
                    ProgressView()
                } else {
                    Text("Show More Comments")
                }
            }
            .buttonStyle(.bordered)
            .disabled(viewModel.isLoadingMoreComments)

            if let error = viewModel.commentsLoadMoreError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func postComment() {
        guard canPostComment else { return }
        commentPosts += 1
        let text = newCommentText
        Task {
            if await viewModel.addComment(text) {
                newCommentText = ""
            }
        }
    }
}

struct PlayerActionRow: View {
    @ObservedObject var viewModel: VideoDetailViewModel
    var extendsToEdges = true
    private var displayed: Video { viewModel.video }
    @EnvironmentObject private var player: PlayerManager
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var watchLater: WatchLaterStore
    @EnvironmentObject private var downloads: DownloadStore
    @EnvironmentObject private var downloadManager: DownloadManager
    @State private var watchLaterError: String?
    @State private var showsPlaylistPicker = false
    @State private var shareTaps = 0

    /// The thumbs-up is the real like — a `videos.rate` write to the account, which is what
    /// puts the video in Liked videos here and in the YouTube app. The heart beside it is this
    /// device's own favourites list, which is what the thumbs-up used to be: tapping it looked
    /// like liking a video on YouTube and never left the phone.
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            FadingPillRow(margin: extendsToEdges ? Theme.Spacing.gutter : 0) {
                HStack(spacing: 8) { pills }
                    .padding(.vertical, 2)
            }

            // Nearly always "sign in with Google", which is the one thing worth saying here.
            if let ratingError = viewModel.ratingError {
                Text(ratingError)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: shareTaps)
        .sheet(isPresented: $showsPlaylistPicker) {
            PlaylistPickerView(video: displayed)
        }
        .alert("Watch Later", isPresented: Binding(
            get: { watchLaterError != nil },
            set: { if !$0 { watchLaterError = nil } }
        )) {
            Button("OK", role: .cancel) { watchLaterError = nil }
        } message: {
            Text(watchLaterError ?? "")
        }
    }

    @ViewBuilder private var pills: some View {
        PlayerActionPill(
            title: displayed.likeCount.map { CountFormatter.abbreviated($0) } ?? String(localized: "Like"),
            systemImage: viewModel.isLiked ? "hand.thumbsup.fill" : "hand.thumbsup",
            isActive: viewModel.isLiked,
            activeTint: .red,
            isBusy: viewModel.isRating
        ) {
            Task { await viewModel.toggleLike() }
        }

        PlayerActionPill(
            title: viewModel.isDisliked ? String(localized: "Dislike") : "",
            systemImage: viewModel.isDisliked ? "hand.thumbsdown.fill" : "hand.thumbsdown",
            isActive: viewModel.isDisliked,
            activeTint: .purple,
            isBusy: viewModel.isRating
        ) {
            Task { await viewModel.toggleDislike() }
        }
        .accessibilityLabel("Dislike")

        PlayerActionPill(
            title: String(localized: "Favorite"),
            systemImage: library.isFavorite(displayed) ? "heart.fill" : "heart",
            isActive: library.isFavorite(displayed),
            activeTint: .pink,
            // Read once the tap has landed: firmer for adding, lighter for removing.
            feedback: .impact(weight: library.isFavorite(displayed) ? .medium : .light)
        ) {
            library.toggleFavorite(displayed)
        }

        PlayerActionPill(
            title: String(localized: "Later", comment: "Short button title that adds the video to Watch Later"),
            systemImage: watchLater.contains(displayed) ? "clock.fill" : "clock",
            isActive: watchLater.contains(displayed),
            activeTint: .indigo,
            isBusy: watchLater.pendingVideoIDs.contains(displayed.id)
        ) {
            Task {
                await watchLater.toggle(displayed)
                watchLaterError = watchLater.errorMessage
            }
        }

        PlayerActionPill(
            title: String(localized: "Playlist", comment: "Short button title that adds the video to a playlist"),
            systemImage: "text.badge.plus",
            feedback: .impact(weight: .light)
        ) {
            showsPlaylistPicker = true
        }

        PlayerDownloadPill(
            video: displayed,
            store: downloads,
            manager: downloadManager
        )

        if let url = displayed.watchURL {
            ShareLink(item: url) {
                PlayerPillFace(title: String(localized: "Share"), systemImage: "square.and.arrow.up")
            }
            .buttonStyle(PillButtonStyle())
            .simultaneousGesture(TapGesture().onEnded { shareTaps += 1 })
        }

        PlayerActionPill(
            title: String(localized: "Picture in Picture"),
            systemImage: "pip.enter"
        ) {
            player.startPictureInPicture()
        }
    }
}

/// The row the pills scroll in, with both of its ends a deliberate choice: cut dead at the edge —
/// a half pill butted against the close button in the player's shelf — or faded out, which says
/// the row carries on. Each end only fades once the content has run past it, so a row that fits,
/// and a row at rest, stay exactly as they were.
private struct FadingPillRow<Content: View>: View {
    /// Room the row keeps around the pills, to bleed out to the screen's edges.
    var margin: CGFloat = 0
    @ViewBuilder let content: Content

    /// How wide the fade gets at an end the content has run past.
    private let fade: CGFloat = 24
    @State private var contentWidth: CGFloat = 0
    @State private var rowWidth: CGFloat = 0
    /// How far the row has been scrolled, from its leading end.
    @State private var offset: CGFloat = 0

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            content
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
        }
        .contentMargins(.horizontal, margin, for: .scrollContent)
        .onScrollGeometryChange(for: CGFloat.self) { geometry in
            geometry.contentOffset.x + geometry.contentInsets.leading
        } action: { _, current in
            offset = current
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { rowWidth = $0 }
        .mask { fadeOut }
        .padding(.horizontal, -margin)
    }

    /// Clear where the content runs past the row, opaque everywhere else.
    private var fadeOut: LinearGradient {
        var stops = [Gradient.Stop(color: .black, location: 0), Gradient.Stop(color: .black, location: 1)]

        if rowWidth > 0 {
            let scrolledOut = min(fade, max(0, offset), rowWidth / 2)
            let stillToCome = min(fade, max(0, contentWidth + 2 * margin - rowWidth - offset), rowWidth - scrolledOut)
            stops = [
                .init(color: .clear, location: 0),
                .init(color: .black, location: scrolledOut / rowWidth),
                .init(color: .black, location: 1 - stillToCome / rowWidth),
                .init(color: .clear, location: 1)
            ]
        }

        return LinearGradient(stops: stops, startPoint: .leading, endPoint: .trailing)
    }
}

/// The download button in the player, in whichever of its four states the video is in.
///
/// It reports progress rather than just "working": a download is the one action in this app that
/// takes minutes, and a pill that only span would leave no way to tell a slow one from a stuck one.
private struct PlayerDownloadPill: View {
    let video: Video
    @ObservedObject var store: DownloadStore
    @ObservedObject var manager: DownloadManager
    @State private var confirmsRemoval = false

    // One pill whose face follows the state, rather than a different pill per state: a tap
    // changes the state, and a pill replaced in the same update would lose its feedback.
    var body: some View {
        let state = store.state(for: video.id)
        PlayerActionPill(
            title: title(for: state),
            systemImage: symbol(for: state),
            isActive: state != nil,
            activeTint: tint(for: state)
        ) {
            switch state {
            case .none: manager.download(video)
            // "Downloaded" says where the video is, not that a tap deletes it.
            case .ready: confirmsRemoval = true
            case .failed: manager.retry(video.id)
            case .paused: manager.resume(video.id)
            case .some: manager.pause(video.id)
            }
        }
        .confirmationDialog(
            "Remove this download?",
            isPresented: $confirmsRemoval,
            titleVisibility: .visible
        ) {
            Button("Remove Download", role: .destructive) { manager.remove(video.id) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The file goes from this device. You can download the video again.")
        }
    }

    private func title(for state: DownloadState?) -> String {
        switch state {
        case .none: return String(localized: "Download")
        case .ready: return String(localized: "Downloaded")
        case .failed: return String(localized: "Retry")
        case .paused: return String(localized: "Paused")
        case .some:
            if manager.networkHold != nil { return String(localized: "Waiting…") }
            guard let fraction = manager.progress[video.id], fraction > 0 else { return String(localized: "Downloading") }
            return fraction.formatted(.percent.precision(.fractionLength(0)))
        }
    }

    private func symbol(for state: DownloadState?) -> String {
        switch state {
        case .none: return "arrow.down.circle"
        case .ready: return "arrow.down.circle.fill"
        case .failed: return "exclamationmark.arrow.circlepath"
        case .paused: return "pause.circle"
        case .some: return "stop.circle"
        }
    }

    private func tint(for state: DownloadState?) -> Color {
        switch state {
        case .none, .ready: return .green
        case .failed: return .orange
        case .paused: return .yellow
        case .some: return .blue
        }
    }
}

/// The face every pill in the player shares, the Share link's included, so they keep one shape.
struct PlayerPillFace: View {
    let title: String
    let systemImage: String
    var isActive: Bool = false
    var activeTint: Color = .red
    /// Swaps the icon for a spinner while a write is in flight, so a tap that has to reach
    /// YouTube and back still looks like it landed.
    var isBusy: Bool = false

    var body: some View {
        HStack(spacing: 7) {
            if isBusy {
                ProgressView()
                    .controlSize(.small)
            } else {
                Image(systemName: systemImage)
                    .font(.subheadline.weight(.semibold))
                    .symbolEffect(.bounce, value: isActive)
            }

            if !title.isEmpty {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .contentTransition(.numericText())
            }
        }
        .foregroundStyle(isActive ? activeTint : Color.primary)
        .padding(.horizontal, 15)
        // A floor rather than a fixed height: the same pill at the default text size, and one
        // that grows instead of clipping its title at the larger ones.
        .frame(minHeight: 38)
        .background(
            Capsule()
                .fill(isActive ? activeTint.opacity(0.16) : Color.appSecondaryBackground)
        )
        .overlay(
            Capsule()
                .strokeBorder(
                    isActive ? activeTint.opacity(0.35) : Color.primary.opacity(0.06),
                    lineWidth: 0.8
                )
        )
        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: isActive)
    }
}

/// A springy press for the pills: a little smaller and dimmer while held.
struct PillButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1.0)
            .opacity(configuration.isPressed ? 0.82 : 1.0)
            .animation(.spring(response: 0.22, dampingFraction: 0.62), value: configuration.isPressed)
    }
}

/// One of the player's actions, felt as well as seen.
private struct PlayerActionPill: View {
    let title: String
    let systemImage: String
    var isActive: Bool = false
    var activeTint: Color = .red
    var isBusy: Bool = false
    var feedback: SensoryFeedback = .impact(weight: .medium)
    let action: () -> Void
    @State private var taps = 0

    var body: some View {
        Button {
            taps += 1
            action()
        } label: {
            PlayerPillFace(
                title: title,
                systemImage: systemImage,
                isActive: isActive,
                activeTint: activeTint,
                isBusy: isBusy
            )
        }
        .buttonStyle(PillButtonStyle())
        .disabled(isBusy)
        .sensoryFeedback(feedback, trigger: taps)
    }
}

/// The round send button beside a comment or reply field: filled with the accent colour
/// once there is something to send, and quiet until then.
private struct SendButton: View {
    let canSend: Bool
    let isSending: Bool
    let diameter: CGFloat
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(canSend ? Color.accentColor : Color.appSecondaryBackground)
                    .frame(width: diameter, height: diameter)

                if isSending {
                    ProgressView()
                        .controlSize(.small)
                        .tint(canSend ? .white : .secondary)
                } else {
                    Image(systemName: "arrow.up")
                        .font(.system(size: diameter * 0.4, weight: .bold))
                        .foregroundStyle(canSend ? Color.white : Color.secondary.opacity(0.5))
                }
            }
        }
        .buttonStyle(PillButtonStyle())
        .disabled(!canSend || isSending)
        .animation(.spring(response: 0.25, dampingFraction: 0.7), value: canSend)
    }
}

struct CommentRowView: View {
    let comment: VideoComment
    @ObservedObject var viewModel: VideoDetailViewModel

    @State private var showsReplies = false
    @State private var showsReplyComposer = false
    @State private var replyText = ""
    @State private var likeTaps = 0
    @State private var replyPosts = 0

    private var canPostReply: Bool {
        !replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            commentContent(comment, avatarSize: 32)

            HStack(spacing: 16) {
                Button {
                    likeTaps += 1
                    Task { await viewModel.toggleCommentLike(comment) }
                } label: {
                    Label(
                        comment.likeCount > 0 ? CountFormatter.abbreviated(comment.likeCount) : String(localized: "Like"),
                        systemImage: comment.isLiked ? "hand.thumbsup.fill" : "hand.thumbsup"
                    )
                    .foregroundStyle(comment.isLiked ? Color.red : Color.secondary)
                }
                .accessibilityHint("Likes or unlikes this comment")
                .disabled(viewModel.ratingComments.contains(comment.id))

                Button("Reply") {
                    withAnimation(.easeInOut(duration: 0.2)) { showsReplyComposer.toggle() }
                }

                if comment.totalReplyCount > 0 || !(viewModel.repliesByParent[comment.id] ?? []).isEmpty {
                    Button(replyButtonTitle) {
                        showsReplies.toggle()
                        if showsReplies {
                            Task { await viewModel.loadReplies(to: comment.id) }
                        }
                    }
                }
            }
            .buttonStyle(.plain)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.leading, 42)

            if showsReplyComposer {
                replyComposer
                    .padding(.leading, 42)
            }

            if showsReplies {
                replies
                    .padding(.leading, 42)
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: likeTaps)
        .sensoryFeedback(.impact(weight: .medium), trigger: replyPosts)
    }

    private var replyButtonTitle: String {
        let count = max(comment.totalReplyCount, viewModel.repliesByParent[comment.id]?.count ?? 0)
        return showsReplies ? String(localized: "Hide Replies") : String(localized: "\(count) replies")
    }

    @ViewBuilder
    private var replies: some View {
        if viewModel.loadingReplies.contains(comment.id) {
            ProgressView().controlSize(.small)
        } else {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(viewModel.repliesByParent[comment.id] ?? []) { reply in
                    commentContent(reply, avatarSize: 26)
                }
            }
        }
    }

    private var replyComposer: some View {
        HStack(alignment: .center, spacing: 8) {
            TextField("Write a reply", text: $replyText, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...3)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.appSecondaryBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .onSubmit { postReply() }

            SendButton(
                canSend: canPostReply,
                isSending: viewModel.sendingReplyTo.contains(comment.id),
                diameter: 32,
                action: postReply
            )
            .accessibilityLabel("Post reply")
        }
    }

    private func commentContent(_ item: VideoComment, avatarSize: CGFloat) -> some View {
        HStack(alignment: .top, spacing: 10) {
            AvatarView(url: item.authorAvatarURL, size: avatarSize)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(item.authorName).font(.caption.weight(.semibold))
                    Text(RelativeDateFormatter.string(from: item.publishedAt))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Text(RichText.attributed(item.text))
                    .font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }

    private func postReply() {
        guard canPostReply else { return }
        replyPosts += 1
        let text = replyText
        Task {
            if await viewModel.reply(text, to: comment.id) {
                replyText = ""
                showsReplyComposer = false
                showsReplies = true
                await viewModel.loadReplies(to: comment.id)
            }
        }
    }

}

/// Native long-press actions on the channel, using the same subscription and bell as its page.
private struct PlayerChannelActions: ViewModifier {
    let channelId: String
    let channelTitle: String
    @EnvironmentObject private var auth: GoogleAuthService
    @EnvironmentObject private var notificationStore: NotificationStore
    @EnvironmentObject private var notifications: NotificationService
    @StateObject private var viewModel: ChannelViewModel
    @State private var confirmsUnsubscribe = false
    @State private var showsNotificationsOff = false

    init(channelId: String, channelTitle: String) {
        self.channelId = channelId
        self.channelTitle = channelTitle
        _viewModel = StateObject(wrappedValue: ChannelViewModel(channelId: channelId))
    }

    func body(content: Content) -> some View {
        content
            .contextMenu {
                if auth.isSignedIn {
                    switch viewModel.subscription {
                    case .unknown:
                        Button("Check Subscription", systemImage: "arrow.clockwise") {
                            Task { await viewModel.loadSubscription(isSignedIn: auth.isSignedIn, reportsError: true) }
                        }
                    case .notSubscribed:
                        Button("Subscribe", systemImage: "plus") {
                            Task { await viewModel.toggleSubscription() }
                        }
                        .disabled(viewModel.isChangingSubscription)
                    case .subscribed:
                        Button("Unsubscribe", systemImage: "person.badge.minus", role: .destructive) {
                            confirmsUnsubscribe = true
                        }
                        .disabled(viewModel.isChangingSubscription)
                    }
                } else {
                    Text("Sign in with Google to subscribe.")
                }

                Button {
                    let wasOptedIn = notificationStore.isOptedIn(channelId)
                    notificationStore.toggleOptIn(channelId)
                    if !wasOptedIn {
                        Task { showsNotificationsOff = await !notifications.requestAuthorizationIfNeeded() }
                    }
                } label: {
                    Label(
                        notificationStore.isOptedIn(channelId)
                            ? "Turn off notifications for this channel"
                            : "Notify me about new videos from this channel",
                        systemImage: notificationStore.isOptedIn(channelId) ? "bell.slash" : "bell.badge"
                    )
                }
            }
            .task(id: auth.isSignedIn) {
                await viewModel.loadSubscription(isSignedIn: auth.isSignedIn)
            }
            .confirmationDialog(
                Text("Unsubscribe from \(channelTitle)?"),
                isPresented: $confirmsUnsubscribe,
                titleVisibility: .visible
            ) {
                Button("Unsubscribe", role: .destructive) {
                    Task { await viewModel.toggleSubscription() }
                }
            }
            .alert("Subscription", isPresented: Binding(
                get: { viewModel.subscriptionError != nil },
                set: { if !$0 { viewModel.subscriptionError = nil } }
            )) {
                Button("OK", role: .cancel) { viewModel.subscriptionError = nil }
            } message: {
                Text(viewModel.subscriptionError ?? "")
            }
            .notificationsOffAlert(isPresented: $showsNotificationsOff)
    }
}
