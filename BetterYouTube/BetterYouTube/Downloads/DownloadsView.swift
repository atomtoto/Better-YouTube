import SwiftUI

/// The Downloads folder, as a screen.
///
/// Two lists, because they answer different questions. What is *here* — playable right now, on a
/// plane, with the phone in flight mode — comes first, because that is what the screen is for.
/// What is still *coming*, or stopped, or went wrong, sits underneath with the buttons to do
/// something about it.
struct DownloadsView: View {
    private var player: PlayerManager { .shared }
    @EnvironmentObject private var store: DownloadStore
    @EnvironmentObject private var manager: DownloadManager
    @EnvironmentObject private var settings: DownloadSettings

    /// The first screen of its own tab, rather than one opened from Library.
    var isTabRoot = false
    @State private var showsRemoveAllConfirmation = false

    var body: some View {
        Group {
            if store.records.isEmpty {
                emptyState
            } else {
                List {
                    if !store.readyRecords.isEmpty {
                        readySection
                    }
                    if !store.pendingRecords.isEmpty {
                        pendingSection
                    }
                    storageSection
                }
                .groupedListStyle()
                .minimizesPlayerBarOnScroll()
            }
        }
        // The page rather than its list: an empty one was left white.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .warmPage()
        .navigationTitle("Downloads")
        .inlineNavigationBar(!isTabRoot)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                PinListButton(list: .downloads)
            }
            if !store.readyRecords.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        let videos = store.downloadedVideos
                        guard let first = videos.first else { return }
                        player.play(first, upNext: Array(videos.dropFirst()))
                    } label: {
                        Label("Play All", systemImage: "play.fill")
                    }
                }
            }
        }
    }

    // MARK: - Sections

    private var readySection: some View {
        Section {
            ForEach(store.readyRecords) { record in
                Button {
                    // The queue is the rest of the folder, so a downloaded video rolls on into
                    // the next downloaded one rather than stopping dead with no network.
                    let videos = store.downloadedVideos
                    player.play(record.video, upNext: videos.after(record.video))
                } label: {
                    DownloadRowView(record: record)
                }
                .buttonStyle(.plain)
                .videoContextMenu(record.video)
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) {
                        manager.remove(record.id)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }
        } header: {
            Text("On This Device")
        } footer: {
            Text("These play with no network at all — here, and anywhere else the video turns up in the app.")
        }
    }

    private var pendingSection: some View {
        Section("Downloading") {
            ForEach(store.pendingRecords) { record in
                DownloadProgressRow(record: record)
            }
        }
    }

    private var storageSection: some View {
        Section {
            LabeledContent(
                "Storage Used",
                value: ByteCountFormatter.string(fromByteCount: store.bytesOnDisk(), countStyle: .file)
            )
            #if os(macOS)
            // A Mac has a Finder, and the folder is otherwise buried in the app's container
            // where nobody would think to look for it.
            Button {
                Platform.revealInFileBrowser(DownloadStore.root)
            } label: {
                Label("Show in Finder", systemImage: "folder")
            }
            #endif

            Button("Remove All Downloads", role: .destructive) {
                showsRemoveAllConfirmation = true
            }
        } footer: {
            Text(Platform.downloadsLocationDescription)
        }
        .confirmationDialog(
            "Remove all downloads?",
            isPresented: $showsRemoveAllConfirmation,
            titleVisibility: .visible
        ) {
            Button("Remove All", role: .destructive) { manager.removeAll() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The files go from this device. Nothing changes on your YouTube account, and you can download them again.")
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if settings.isConfigured {
            ContentUnavailableView(
                "No Downloads Yet",
                systemImage: "arrow.down.circle",
                description: Text("Hold any video and choose Download. It lands in the Downloads folder and plays from there wherever you find it again — including with no network.")
            )
        } else {
            ScrollView {
                VStack(spacing: 16) {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 44))
                        .foregroundStyle(.tertiary)
                    Text("Downloads are off")
                        .font(.title3.bold())
                    Text("""
                    Choose On This Device in Settings → Downloads to download directly from \
                    YouTube. You can also configure your own server below.
                    """)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                    VStack(alignment: .leading, spacing: 12) {
                        Label {
                            Text("**Somebody sent you a link or a QR code?** Open it, or scan it with the camera. That is the whole setup.")
                        } icon: {
                            Image(systemName: "qrcode.viewfinder")
                        }
                        Label {
                            Text("**Running it yourself?** The `resolver` folder in this project is a `docker compose up`, then paste the address into Settings.")
                        } icon: {
                            Image(systemName: "server.rack")
                        }
                    }
                    .font(.footnote)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .cardBackground()

                    OpenSettingsButton()
                }
                .padding(Theme.Spacing.gutter * 2)
                .frame(maxWidth: .infinity)
            }
        }
    }
}

/// A finished download: artwork from the disk, so the row draws with no network.
struct DownloadRowView: View {
    let record: DownloadRecord
    @EnvironmentObject private var store: DownloadStore

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            ArtworkView(url: store.artworkURL(for: record.video), duration: record.video.duration)
                .frame(width: Theme.Size.compactThumbnail, height: Theme.Size.compactThumbnail * 9 / 16)

            VStack(alignment: .leading, spacing: 3) {
                Text(record.video.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(2)
                    .foregroundStyle(.primary)
                Text(record.video.channelTitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            Spacer(minLength: 0)

            Image(systemName: "arrow.down.circle.fill")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    private var subtitle: String {
        var parts = [record.quality.title]
        if !record.sizeDescription.isEmpty { parts.append(record.sizeDescription) }
        return parts.joined(separator: " · ")
    }
}

/// A download that hasn't landed yet — or stopped on the way, which is the case worth designing
/// for: it says what happened and offers the one button that helps.
struct DownloadProgressRow: View {
    let record: DownloadRecord
    @EnvironmentObject private var store: DownloadStore
    @EnvironmentObject private var manager: DownloadManager

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                ArtworkView(url: store.artworkURL(for: record.video))
                    .frame(width: 88, height: 88 * 9 / 16)

                VStack(alignment: .leading, spacing: 3) {
                    Text(record.video.title)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(2)
                    Text(statusLine)
                        .font(.caption)
                        .foregroundStyle(isFailed ? Color.orange : Color.secondary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 0)
            }

            if !isFailed {
                ProgressView(value: fraction)
                    .tint(.red)
            }

            HStack(spacing: 14) {
                switch record.state {
                case .downloading, .resolving, .queued, .processing:
                    Button("Pause") { manager.pause(record.id) }
                case .paused:
                    Button("Resume") { manager.resume(record.id) }
                case .failed:
                    Button("Try Again") { manager.retry(record.id) }
                case .ready:
                    EmptyView()
                }

                Button("Remove", role: .destructive) { manager.remove(record.id) }

                Spacer()
            }
            .font(.footnote.weight(.semibold))
            .buttonStyle(.plain)
        }
        .padding(.vertical, 4)
    }

    private var isFailed: Bool {
        if case .failed = record.state { return true }
        return false
    }

    /// Live progress while a transfer is running, and the manifest's own figure otherwise — which
    /// is what keeps a paused download's bar where it was rather than at zero.
    private var fraction: Double {
        manager.progress[record.id] ?? record.fraction
    }

    private var statusLine: String {
        switch record.state {
        case .queued:
            return manager.networkHold ?? String(localized: "Waiting…")
        case .resolving:
            return String(localized: "Finding the file…")
        case .downloading:
            // The transfer is the system's, which holds it until there is a connection for it.
            if let hold = manager.networkHold { return hold }
            guard record.totalBytes > 0 else { return String(localized: "Downloading…") }
            let percent = fraction.formatted(.percent.precision(.fractionLength(0)))
            let size = ByteCountFormatter.string(fromByteCount: record.totalBytes, countStyle: .file)
            return String(localized: "\(percent) of \(size)", comment: "Download progress: 45% of 120 MB")
        case .processing:
            return String(localized: "Finishing video…")
        case .paused:
            return String(localized: "Paused")
        case .ready:
            return String(localized: "Downloaded")
        case .failed(let reason):
            return reason
        }
    }
}

// MARK: - The download action, wherever a video is offered

/// The Download entry in a video's menu.
///
/// One button covering every state a video can be in, because a menu row that changes its mind is
/// easier to use than four rows that are usually disabled: it downloads, or it cancels what is in
/// flight, or it removes what is already here.
struct DownloadMenuButton: View {
    let video: Video
    /// Handed in rather than read from the environment, for the same reason `PlayerActions` is:
    /// this is built inside a menu, which is a presentation of its own, and an
    /// `@EnvironmentObject` resolved in there has no owner to find.
    @ObservedObject var store: DownloadStore
    @ObservedObject var manager: DownloadManager

    var body: some View {
        switch store.state(for: video.id) {
        case .none:
            Button {
                manager.download(video)
            } label: {
                Label("Download", systemImage: "arrow.down.circle")
            }

        case .ready:
            Button(role: .destructive) {
                manager.remove(video.id)
            } label: {
                Label("Remove Download", systemImage: "trash")
            }

        case .failed:
            Button {
                manager.retry(video.id)
            } label: {
                Label("Retry Download", systemImage: "arrow.clockwise")
            }
            Button(role: .destructive) {
                manager.remove(video.id)
            } label: {
                Label("Cancel Download", systemImage: "xmark")
            }

        case .paused:
            Button {
                manager.resume(video.id)
            } label: {
                Label("Resume Download", systemImage: "arrow.down.circle")
            }
            Button(role: .destructive) {
                manager.remove(video.id)
            } label: {
                Label("Cancel Download", systemImage: "xmark")
            }

        case .some:
            Button(role: .destructive) {
                manager.remove(video.id)
            } label: {
                Label("Cancel Download", systemImage: "xmark")
            }
        }
    }
}

/// The audio of a downloaded video, as the menu entries that make it and then offer it.
///
/// Only ever built for a video that is on the device: a stream has no file to take a sound out of.
/// The file itself is asked of the disk, so what the menu says survives a relaunch, the extraction
/// being closed, and a file deleted from the Files app behind the app's back.
struct DownloadAudioMenuItems: View {
    let videoId: String
    /// Handed in rather than read from the environment, for the same reason `DownloadMenuButton`
    /// has its store handed in: this is built inside a menu, which is a presentation of its own.
    @ObservedObject var extraction: AudioExtraction

    var body: some View {
        if let file = DownloadedAudio.existingFile(for: videoId) {
            ShareLink(item: file) {
                Label("Share Audio File", systemImage: "square.and.arrow.up")
            }
            Button(role: .destructive) {
                extraction.remove(videoId)
            } label: {
                Label("Delete Audio File", systemImage: "trash")
            }
        } else if extraction.isExtracting(videoId) {
            Button {} label: {
                Label("Extracting Audio…", systemImage: "waveform")
            }
            .disabled(true)
        } else {
            Button {
                extraction.extract(videoId)
            } label: {
                Label("Extract Audio", systemImage: "waveform")
            }
        }
    }
}

/// The last extraction that went wrong.
///
/// Attached once, at the root of the app, because an extraction is started from a menu that lives
/// wherever a downloaded video does — and an alert in each of those menus would be the same alert
/// written out again, at the risk of two of them presenting at once.
struct AudioExtractionAlert: ViewModifier {
    @ObservedObject private var extraction = AudioExtraction.shared

    func body(content: Content) -> some View {
        content.alert("Audio Extraction", isPresented: Binding(
            get: { extraction.errorMessage != nil },
            set: { if !$0 { extraction.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { extraction.errorMessage = nil }
        } message: {
            Text(extraction.errorMessage ?? "")
        }
    }
}

extension View {
    func audioExtractionAlert() -> some View { modifier(AudioExtractionAlert()) }
}

/// The last download that stopped, said wherever the app is and with the way to try again.
///
/// Attached once, at the root of the app, for the same reason as `AudioExtractionAlert`: said only
/// in the Downloads list, a failure went unseen by anyone who had started it from somewhere else.
struct DownloadFailureAlert: ViewModifier {
    @ObservedObject private var manager = DownloadManager.shared

    func body(content: Content) -> some View {
        content.alert(
            "Download failed",
            isPresented: Binding(
                get: { manager.failure != nil },
                set: { if !$0 { manager.failure = nil } }
            ),
            presenting: manager.failure
        ) { failure in
            if let videoID = failure.videoID {
                Button("Try Again") { manager.retry(videoID) }
            }
            Button("OK", role: .cancel) {}
        } message: { failure in
            if let title = failure.title {
                Text(verbatim: "\(title)\n\n\(failure.message)")
            } else {
                Text(verbatim: failure.message)
            }
        }
    }
}

extension View {
    func downloadFailureAlert() -> some View { modifier(DownloadFailureAlert()) }
}

/// The small mark on a card's artwork saying this one is on the device.
///
/// Deliberately the same glyph in the same corner everywhere, because its whole job is to be
/// recognised without being read.
struct DownloadedBadge: View {
    var body: some View {
        Image(systemName: "arrow.down")
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 22, height: 22)
            .glassEffect(.regular, in: Circle())
            .padding(6)
            .environment(\.colorScheme, .dark)
    }
}

#Preview {
    NavigationStack { DownloadsView() }
        .environmentObject(PlayerManager.shared)
        .environmentObject(DownloadStore.shared)
        .environmentObject(DownloadManager.shared)
        .environmentObject(DownloadSettings.shared)
        .environmentObject(LibraryStore.shared)
        .environmentObject(WatchLaterStore.shared)
}

// MARK: - Setting a service up by link

/// What a configuration link opens: what it points at, and a choice about it.
///
/// Deliberately a decision rather than a notification. A link is something anyone can send, and
/// accepting one silently would mean a message from a stranger could route every video you
/// download through their server. So the host is the largest thing on the sheet, and nothing is
/// saved until the button is pressed.
struct DownloadConfigImportView: View {
    let link: DownloadConfigLink
    @EnvironmentObject private var settings: DownloadSettings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 48))
                    .foregroundStyle(.tint)

                VStack(spacing: 8) {
                    Text("Use this download service?")
                        .font(.title3.bold())
                        .multilineTextAlignment(.center)

                    Text(link.displayHost)
                        .font(.headline.monospaced())
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                }

                VStack(alignment: .leading, spacing: 10) {
                    Label(
                        "Every video you download will be fetched through this server, which will see which videos they are.",
                        systemImage: "eye"
                    )
                    if !link.token.isEmpty {
                        Label("The link carries an access token, which will be saved too.", systemImage: "key")
                    }
                    if link.isInsecure {
                        Label(
                            "This address is plain http, so nothing sent to it is encrypted.",
                            systemImage: "exclamationmark.triangle"
                        )
                        .foregroundStyle(.orange)
                    }
                    if settings.endpointURL != nil {
                        Label("This replaces the service already set up.", systemImage: "arrow.triangle.2.circlepath")
                    }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .cardBackground()

                Text("Only accept this from someone you trust.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)

                Spacer()

                Button {
                    settings.backend = .server
                    settings.endpoint = link.endpoint
                    settings.token = link.token
                    dismiss()
                } label: {
                    Text("Use This Service")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(Theme.Spacing.gutter)
            .navigationTitle("Downloads")
            .inlineNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}

/// The other end of the same link: hand your own setup to someone else.
///
/// The token is left out unless it is asked for. A QR code ends up photographed, shown on a
/// screen and shared onwards far more casually than a password ever is, and most of the time the
/// address alone is what the other person needs.
struct DownloadConfigShareView: View {
    @EnvironmentObject private var settings: DownloadSettings
    @Environment(\.dismiss) private var dismiss
    @State private var includesToken = false

    private var link: DownloadConfigLink {
        DownloadConfigLink(
            endpoint: settings.trimmedEndpoint,
            token: includesToken ? settings.token : ""
        )
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    if let url = link.url {
                        QRCodeView(text: url.absoluteString)
                            .artworkShadow()

                        Text("Point a camera at this to set up the same service on another phone.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)

                        if !settings.token.isEmpty {
                            Toggle("Include the access token", isOn: $includesToken)
                                .font(.subheadline)
                                .padding(.horizontal, 4)
                        }

                        Text(url.absoluteString)
                            .font(.caption.monospaced())
                            .foregroundStyle(.tertiary)
                            .textSelection(.enabled)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 4)

                        ShareLink(item: url) {
                            Label("Share Link", systemImage: "square.and.arrow.up")
                                .font(.subheadline.weight(.semibold))
                        }

                        if includesToken {
                            Label(
                                "Anyone who gets this can use your resolver. Send it the way you'd send a password.",
                                systemImage: "exclamationmark.triangle.fill"
                            )
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .multilineTextAlignment(.center)
                        }
                    } else {
                        Text("Set a download service up first and there will be something to share.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(Theme.Spacing.gutter)
            }
            .navigationTitle("Share Setup")
            .inlineNavigationBar()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
