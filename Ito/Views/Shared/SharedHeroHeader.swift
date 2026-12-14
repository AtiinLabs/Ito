import SwiftUI
import Nuke
import NukeUI

/// An opaque, muted artwork-tinted surface shared by a series detail hero and its content.
struct SeriesArtworkAtmosphere: View {
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    let theme: ThemeColors?

    var body: some View {
        let canvas = Color(uiColor: .systemBackground)
        let useNeutralSurface = colorSchemeContrast == .increased || reduceTransparency

        canvas
            .overlay {
                if !useNeutralSurface, let theme {
                    Color(hex: theme.dominantHex)
                        .opacity(0.14)
                        .overlay(Color(hex: theme.secondaryHex).opacity(0.10))
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: theme)
    }
}

public struct SharedHeroHeader: View {
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @Environment(\.sourceCoverRequests) private var coverRequests
    private let imageSourceID: String?

    private func imageRequest(_ url: URL) -> ImageRequest? {
        guard let imageSourceID else { return ImageRequest(url: url) }
        return coverRequests.request(url, pluginID: imageSourceID)
    }
    public let title: String
    public let backdropURL: String?
    public let coverURL: String?
    public let authorOrStudio: String?
    public let statusLabel: String?
    /// Shown as given next to the status badge: the plugin's name, or a Discover label.
    public let sourceLabel: String
    public let artworkTheme: ThemeColors?
    public var onImageLoaded: ((UIImage) -> Void)?

    public init(
        title: String,
        backdropURL: String? = nil,
        coverURL: String?,
        authorOrStudio: String?,
        statusLabel: String?,
        sourceLabel: String,
        sourcePluginID: String? = nil,
        artworkTheme: ThemeColors? = nil,
        onImageLoaded: ((UIImage) -> Void)? = nil
    ) {
        self.title = title
        self.imageSourceID = sourcePluginID
        self.backdropURL = backdropURL
        self.coverURL = coverURL
        self.authorOrStudio = authorOrStudio
        self.statusLabel = statusLabel
        self.sourceLabel = sourceLabel
        self.artworkTheme = artworkTheme
        self.onImageLoaded = onImageLoaded
    }

    private let artworkHeight: CGFloat = 248
    private let posterOverlap: CGFloat = 72

    private var usesNeutralSurface: Bool {
        colorSchemeContrast == .increased || reduceTransparency
    }

    private var showsArtwork: Bool {
        !usesNeutralSurface && (backdropURL != nil || coverURL != nil)
    }

    public var body: some View {
        let overlap = showsArtwork ? posterOverlap : 0
        VStack(spacing: -overlap) {
            if showsArtwork {
                heroArtwork
                    .frame(height: artworkHeight)
                    .mask {
                        LinearGradient(
                            stops: [
                                .init(color: .black, location: 0.35),
                                .init(color: .clear, location: 1)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
            }

            HStack(alignment: .bottom, spacing: 14) {
                sharpCoverView
                heroMetadata
                    // Keep adaptive text below the photo, even when larger type wraps the title.
                    .padding(.top, overlap)
                    .padding(.bottom, 12)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.top, showsArtwork ? 0 : 16)
            .padding(.bottom, 16)
        }
        .frame(maxWidth: .infinity)
        .background(SeriesArtworkAtmosphere(theme: artworkTheme))
        .clipped()
    }

    @ViewBuilder
    private var heroArtwork: some View {
        if let backdropURL,
           let url = URL(string: backdropURL),
           let request = imageRequest(url) {
            ZStack {
                coverBackground
                LazyImage(request: request) { state in
                    if let image = state.image {
                        Color.clear.overlay(image.resizable().scaledToFill())
                    } else {
                        Color.clear
                    }
                }
                .processors([.resize(width: 900)])
                .frame(maxWidth: .infinity, maxHeight: artworkHeight)
                .clipped()
            }
        } else {
            coverBackground
        }
    }

    @ViewBuilder
    private var coverBackground: some View {
        if let coverURL, let url = URL(string: coverURL), let request = imageRequest(url) {
            LazyImage(request: request) { state in
                if let image = state.image {
                    Color.clear
                        .overlay(image.resizable().scaledToFill())
                        .clipped()
                } else {
                    Color.clear
                }
            }
            .processors([.resize(width: 400)])
            .frame(maxWidth: .infinity, maxHeight: artworkHeight)
            .blur(radius: 22)
            .clipped()
        } else {
            Color.clear
        }
    }

    private var sharpCoverView: some View {
        Group {
            if let coverURL = coverURL, let url = URL(string: coverURL) {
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
                        Color.itoCardBackground.overlay(ProgressView().tint(.white))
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
        .frame(width: 130, height: 195)
        .cornerRadius(10)
        .clipped()
        .shadow(color: .black.opacity(0.5), radius: 14, x: 0, y: 6)
    }

    private var heroMetadata: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title)
                .font(.title2).fontWeight(.bold)
                .foregroundStyle(.primary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)

            if let authorOrStudio = authorOrStudio, !authorOrStudio.isEmpty {
                Text(authorOrStudio)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            HStack(spacing: 6) {
                if let label = statusLabel {
                    HeroBadge(label: label)
                }
                HeroBadge(label: sourceLabel)
            }
        }
    }
}

private struct HeroBadge: View {
    let label: String

    var body: some View {
        Text(label).font(.caption2).fontWeight(.medium)
            .lineLimit(1).minimumScaleFactor(0.8)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Color(.tertiarySystemFill))
            .foregroundStyle(.primary)
            .cornerRadius(5)
    }
}
