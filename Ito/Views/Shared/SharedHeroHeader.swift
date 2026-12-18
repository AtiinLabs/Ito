import SwiftUI
import Nuke
import NukeUI

/// A pane-local surface with bounded light and dark tones for legibility.
struct SeriesArtworkAtmosphere: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    let theme: ThemeColors?

    var body: some View {
        Color(uiColor: .systemBackground)
            .overlay {
                if colorSchemeContrast != .increased, !reduceTransparency,
                   let theme,
                   let leading = tone(theme.dominantHex) ?? tone(theme.secondaryHex) {
                    LinearGradient(
                        colors: [leading, tone(theme.secondaryHex, secondary: true) ?? leading],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: theme)
    }

    private func tone(_ hex: String, secondary: Bool = false) -> Color? {
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        guard UIColor(Color(hex: hex)).getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: nil),
              saturation * brightness >= 0.10 else { return nil }
        if colorScheme == .dark {
            return Color(hue: hue, saturation: max(0.63, saturation), brightness: secondary ? 0.23 : 0.36)
        }
        let strength = min(0.36, max(0.23, saturation * 0.45))
        return Color(hue: hue, saturation: strength * (secondary ? 0.65 : 1), brightness: 0.98)
    }
}

struct SharedHeroHeader<Actions: View>: View {
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.sourceCoverRequests) private var coverRequests

    @State private var failedArtworkURLs: Set<URL> = []
    @State private var showsPoster = false
    @StateObject private var posterSaver = PosterSaveModel()

    private let imageSourceID: String?
    private let actions: () -> Actions
    private let title: String
    private let backdropURL: String?
    private let coverURL: String?
    private let authorOrStudio: String?
    private let statusLabel: String?
    private let sourceLabel: String
    private let onImageLoaded: ((UIImage) -> Void)?
    private let onArtworkColors: ((URL, ThemeColors?) -> Void)?

    init(
        title: String,
        backdropURL: String? = nil,
        coverURL: String?,
        authorOrStudio: String?,
        statusLabel: String?,
        sourceLabel: String,
        sourcePluginID: String? = nil,
        onImageLoaded: ((UIImage) -> Void)? = nil,
        onArtworkColors: ((URL, ThemeColors?) -> Void)? = nil,
        @ViewBuilder actions: @escaping () -> Actions
    ) {
        self.title = title
        self.backdropURL = backdropURL
        self.coverURL = coverURL
        self.authorOrStudio = authorOrStudio
        self.statusLabel = statusLabel
        self.sourceLabel = sourceLabel
        self.imageSourceID = sourcePluginID
        self.onImageLoaded = onImageLoaded
        self.onArtworkColors = onArtworkColors
        self.actions = actions
    }

    private var backdropArtwork: (url: URL, request: ImageRequest)? {
        guard let backdropURL,
              let url = URL(string: backdropURL),
              let request = imageRequest(url) else { return nil }
        return (url, request)
    }

    private var coverArtwork: (url: URL, request: ImageRequest)? {
        guard let coverURL,
              let url = URL(string: coverURL),
              let request = imageRequest(url) else { return nil }
        return (url, request)
    }

    private var preferredArtwork: (url: URL, request: ImageRequest)? {
        if let backdropArtwork, !failedArtworkURLs.contains(backdropArtwork.url) {
            return backdropArtwork
        }
        if let coverArtwork, !failedArtworkURLs.contains(coverArtwork.url) {
            return coverArtwork
        }
        return nil
    }

    private var showsArtwork: Bool {
        colorSchemeContrast != .increased && !reduceTransparency && preferredArtwork != nil
    }

    private func imageRequest(_ url: URL) -> ImageRequest? {
        guard let imageSourceID else { return ImageRequest(url: url) }
        return coverRequests.request(url, pluginID: imageSourceID)
    }

    private var artworkHeight: CGFloat { dynamicTypeSize.isAccessibilitySize ? 250 : 310 }
    private var metadataInset: CGFloat { dynamicTypeSize.isAccessibilitySize ? 170 : 200 }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 12) {
                    sharpCoverView
                    heroMetadata
                }
            } else {
                HStack(alignment: .center, spacing: 14) {
                    sharpCoverView
                    heroMetadata
                }
            }
            actions()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.top, showsArtwork ? metadataInset : 16)
        .padding(.bottom, 16)
        .background(alignment: .top) {
            if showsArtwork {
                heroBackdrop
            }
        }
        .onChange(of: backdropURL) { _ in failedArtworkURLs.removeAll() }
        .onChange(of: coverURL) { _ in failedArtworkURLs.removeAll() }
    }

    /// Extends the artwork to the top edge of the pane at rest. The layer grows by however far the header sits below
    /// the screen top and is lifted back by the same amount, so pulling down stretches it instead of revealing a gap.
    private var heroBackdrop: some View {
        GeometryReader { geometry in
            let lift = max(geometry.frame(in: .global).minY, 0)
            heroArtwork
                .frame(height: artworkHeight + lift)
                .mask {
                    LinearGradient(
                        stops: [
                            .init(color: .black, location: 0.42),
                            .init(color: .black.opacity(0.16), location: 0.71),
                            .init(color: .clear, location: 0.87)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
                .offset(y: -lift)
                .accessibilityHidden(true)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private var heroArtwork: some View {
        if let artwork = preferredArtwork {
            LazyImage(request: artwork.request) { state in
                if let image = state.image, let sourceImage = state.imageContainer?.image {
                    renderedArtwork(image, sampling: sourceImage, url: artwork.url)
                } else if state.error != nil {
                    Color.clear.onAppear { failedArtworkURLs.insert(artwork.url) }
                } else {
                    Color.clear
                }
            }
            .processors([.resize(width: artwork.url == backdropArtwork?.url ? 900 : 400)])
            .id(artwork.url)
        }
    }

    private func renderedArtwork(_ image: Image, sampling artwork: UIImage, url: URL) -> some View {
        Color.clear
            .overlay(
                image.resizable()
                    .scaledToFill()
                    .blur(radius: url == backdropArtwork?.url ? 0 : 18)
            )
            .clipped()
            .task(id: url) {
                guard let onArtworkColors,
                      showsArtwork,
                      preferredArtwork?.url == url else { return }
                let colors = await ColorExtractor.shared.extractArtworkColors(from: artwork)
                guard !Task.isCancelled,
                      showsArtwork,
                      preferredArtwork?.url == url else { return }
                onArtworkColors(url, colors)
            }
    }

    /// The full-size poster request: the same source request as the header, without the header's downscaling.
    private var posterRequest: ImageRequest? {
        guard let coverURL, let url = URL(string: coverURL) else { return nil }
        return imageRequest(url)
    }

    private var sharpCoverView: some View {
        Group {
            if let coverURL, let url = URL(string: coverURL) {
                LazyImage(request: imageRequest(url)) { state in
                    if let image = state.image {
                        Color.clear
                            .overlay(image.resizable().scaledToFill())
                            .clipped()
                            .onAppear {
                                if let uiImage = state.imageContainer?.image {
                                    onImageLoaded?(uiImage)
                                }
                            }
                    } else if state.error != nil {
                        Color.itoCardBackground
                    } else {
                        Color.itoCardBackground.overlay(ProgressView())
                    }
                }
                .processors([.resize(width: 400)])
            } else {
                ZStack {
                    Color.itoCardBackground
                    Image(systemName: "photo.on.rectangle.angled").foregroundStyle(.tertiary)
                }
            }
        }
        .frame(width: 108, height: 162)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .shadow(color: .black.opacity(0.24), radius: 12, x: 0, y: 5)
        .overlay {
            PosterSavedBadge(visible: posterSaver.succeeded)
                .animation(.easeInOut(duration: 0.2), value: posterSaver.succeeded)
        }
        .posterSaveFailureAlert(posterSaver)
        .modifier(PosterInteractions(request: posterRequest, title: title, showsPoster: $showsPoster, saver: posterSaver))
    }

    private var heroMetadata: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title)
                .font(.title.weight(.bold))
                .lineLimit(4)
                .minimumScaleFactor(0.8)
                .foregroundStyle(.primary)
                .accessibilityAddTraits(.isHeader)
                .fixedSize(horizontal: false, vertical: true)

            if let authorOrStudio, !authorOrStudio.isEmpty {
                Text(authorOrStudio)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            HStack(spacing: 6) {
                if let statusLabel {
                    HeroBadge(label: statusLabel)
                }
                HeroBadge(label: sourceLabel)
            }
        }
    }
}

/// Tap opens the full-size poster; press and hold offers Save to Photos. Without a poster the cover stays decorative.
private struct PosterInteractions: ViewModifier {
    let request: ImageRequest?
    let title: String
    @Binding var showsPoster: Bool
    @ObservedObject var saver: PosterSaveModel

    func body(content: Content) -> some View {
        if let request {
            content
                .contentShape(RoundedRectangle(cornerRadius: 10))
                .onTapGesture { showsPoster = true }
                .contextMenu {
                    Button {
                        showsPoster = true
                    } label: {
                        Label {
                            Text("Show Poster", comment: "Opens the series poster at full size.")
                        } icon: {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                        }
                    }
                    Button {
                        saver.save(request)
                    } label: {
                        Label {
                            Text("Save to Photos", comment: "Saves the poster image to the photo library.")
                        } icon: {
                            Image(systemName: "square.and.arrow.down")
                        }
                    }
                }
                .accessibilityElement()
                .accessibilityLabel(Text("Show Poster", comment: "Opens the series poster at full size."))
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { showsPoster = true }
                .accessibilityAction(named: Text("Save to Photos", comment: "Saves the poster image to the photo library.")) {
                    saver.save(request)
                }
                .accessibilityIdentifier("seriesPoster")
                .fullScreenCover(isPresented: $showsPoster) {
                    PosterViewer(request: request, title: title)
                }
        } else {
            content.accessibilityHidden(true)
        }
    }
}

private struct HeroBadge: View {
    let label: String

    var body: some View {
        Text(label)
            .font(.caption2.weight(.semibold))
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.itoBadgeBackground, in: Capsule())
            .foregroundStyle(.primary)
    }
}
