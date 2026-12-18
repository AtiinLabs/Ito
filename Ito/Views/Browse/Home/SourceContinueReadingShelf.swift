import SwiftUI
import Nuke
import NukeUI
import ito_runner

/// Reading progress belongs to the host, not the plugin's home response.
struct SourceContinueReadingShelf<Destination: View>: View {
    let items: [SourceContinueReading]
    let width: CGFloat
    let makeDestination: (SourceContinueReading) -> Destination

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.sourceCoverRequests) private var coverRequests
    @Environment(\.imageSourceID) private var imageSourceID

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(shelfTitle)
                .font(.title3.bold())
                .padding(.horizontal, 20)
            if dynamicTypeSize.isAccessibilitySize {
                LazyVStack(spacing: 12) {
                    ForEach(items) { item in
                        card(item)
                    }
                }
                .padding(.horizontal, 20)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 12) {
                        ForEach(items) { item in
                            card(item)
                                .frame(width: min(max(width - 70, 240), 320))
                        }
                    }
                    .padding(.horizontal, 20)
                }
            }
        }
    }

    private func card(_ item: SourceContinueReading) -> some View {
        NavigationLink(destination: makeDestination(item)) {
            HStack(alignment: .center, spacing: 12) {
                cover(item.entry)
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: title(item.entry))
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                        .foregroundStyle(.primary)
                    if let subtitle = item.subtitle {
                        Text(verbatim: subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let progress = item.progress, progress.isFinite, (0...1).contains(progress) {
                        ProgressView(value: progress)
                            .tint(.accentColor)
                            .accessibilityLabel(Text("Saved progress", comment: "Accessible label of a saved reading or watching progress bar."))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(12)
            .frame(minHeight: 100)
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }

    private func cover(_ entry: MediaEntry) -> some View {
        Group {
            if let cover = coverURL(entry) {
                LazyImage(request: coverRequests.request(cover, pluginID: imageSourceID)) { state in
                    if let image = state.image {
                        image.resizable().scaledToFill()
                    } else {
                        Color.secondary.opacity(0.12)
                    }
                }
                .processors([.resize(width: 100)])
            } else {
                Color.secondary.opacity(0.12)
            }
        }
        .frame(width: 50, height: 75)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityHidden(true)
    }

    private func title(_ entry: MediaEntry) -> String {
        switch entry {
        case .manga(let media): media.title
        case .anime(let media): media.title
        case .novel(let media): media.title
        }
    }

    private var shelfTitle: String {
        if items.allSatisfy({ if case .anime = $0.entry { return true }; return false }) {
            return String(localized: "Continue Watching", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Source home shelf of saved anime with local watching progress.")
        }
        if items.contains(where: { if case .anime = $0.entry { return true }; return false }) {
            return String(localized: "Continue", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Source home shelf combining saved reading and watching progress.")
        }
        return String(localized: "Continue Reading", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Source home shelf of saved titles with local reading progress.")
    }

    private func coverURL(_ entry: MediaEntry) -> URL? {
        let value: String?
        switch entry {
        case .manga(let media): value = media.cover
        case .anime(let media): value = media.cover
        case .novel(let media): value = media.cover
        }
        return value.flatMap(URL.init(string:))
    }
}
