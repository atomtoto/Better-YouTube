import SwiftUI

/// Shared design tokens so every screen reads as one system.
enum Theme {
    enum Radius {
        static let thumbnail: CGFloat = 10
        static let card: CGFloat = 14
        static let hero: CGFloat = 18
    }

    enum Spacing {
        static let section: CGFloat = 28
        static let card: CGFloat = 14
        static let gutter: CGFloat = 16
    }

    enum Size {
        static let compactThumbnail: CGFloat = 132
    }
}

extension View {
    /// Soft elevation used on artwork, matching the depth Apple Music gives its cards.
    func artworkShadow() -> some View {
        shadow(color: .black.opacity(0.18), radius: 10, x: 0, y: 5)
    }

    func cardBackground(cornerRadius: CGFloat = Theme.Radius.card) -> some View {
        background(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Color.appSecondaryBackground)
        )
    }
}

/// A consistent label for links that leave the app. Hierarchical rendering keeps the arrow in
/// the accent color and gives the surrounding circle its secondary level.
struct ExternalLinkLabel: View {
    let title: LocalizedStringKey

    init(_ title: LocalizedStringKey) {
        self.title = title
    }

    var body: some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: "arrow.up.forward.circle")
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(Color.accentColor)
        }
    }
}

/// How far a video has played, drawn the same way wherever it shows: an accent line along the
/// foot of whatever holds it, rounded at its end, with the holder's own shape clipping its start.
struct PlaybackLineProgressViewStyle: ProgressViewStyle {
    func makeBody(configuration: Configuration) -> some View {
        GeometryReader { proxy in
            Capsule()
                .fill(Color.accentColor)
                .frame(width: proxy.size.width * (configuration.fractionCompleted ?? 0))
                .frame(maxHeight: .infinity, alignment: .bottom)
        }
        .frame(height: 2.5)
    }
}

extension ProgressViewStyle where Self == PlaybackLineProgressViewStyle {
    static var playbackLine: Self { .init() }
}

/// 16:9 artwork with a rounded, continuous corner, an optional duration badge, and — for a video
/// left part-way through — how far it got, along the foot of the picture as the mini player draws it.
struct ArtworkView: View {
    let url: URL?
    var duration: String?
    var cornerRadius: CGFloat = Theme.Radius.thumbnail
    /// The share already watched, 0...1, or nil for a video not started or finished.
    var progress: Double? = nil

    @Environment(\.displayScale) private var displayScale
    /// The width it is drawn at, which decides the size of picture to fetch. Nothing is fetched
    /// before layout has said.
    @State private var width: CGFloat = 0

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            // The frame decides the size, never the picture: a smaller thumbnail is 4:3 with black
            // bands above and below, and filling the 16:9 frame from behind this crops them away
            // rather than letting the picture grow the view to its own shape.
            Color.clear.overlay {
                AsyncImage(url: width > 0 ? ImageSizing.video(url, pixelWidth: width * displayScale) : nil) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().aspectRatio(contentMode: .fill)
                    // Only for a picture on its way: with no address there is none, and it would
                    // spin for good.
                    case .empty where url != nil:
                        placeholder.overlay(ProgressView().controlSize(.small))
                    default:
                        placeholder.overlay(
                            Image(systemName: "play.rectangle")
                                .font(.title2)
                                .foregroundStyle(.tertiary)
                        )
                    }
                }
            }

            if let duration, !duration.isEmpty {
                Text(duration)
                    .font(.caption2.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .glassEffect(.regular, in: Capsule())
                    .environment(\.colorScheme, .dark)
                    .padding(6)
            }

            if let progress {
                ProgressView(value: progress)
                    .progressViewStyle(.playbackLine)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .accessibilityLabel("Watched")
                    .accessibilityValue(Text(progress, format: .percent.precision(.fractionLength(0))))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
        )
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    private var placeholder: some View {
        Rectangle().fill(Color.appTertiaryFill)
    }
}

/// Circular channel avatar with a graceful fallback.
struct AvatarView: View {
    let url: URL?
    var size: CGFloat = 44
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        AsyncImage(url: ImageSizing.avatar(url, pixelSize: size * displayScale)) { phase in
            if case .success(let image) = phase {
                image.resizable().aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    Circle().fill(Color.appTertiaryFill)
                    Image(systemName: "person.fill")
                        .font(.system(size: size * 0.45))
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}
