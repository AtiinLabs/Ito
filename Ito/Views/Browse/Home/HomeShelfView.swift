import SwiftUI
import Nuke
import NukeUI
import ito_runner

struct HomeShelfView: View {
    @Environment(\.sourceCoverRequests) private var coverRequests
    @Environment(\.imageSourceID) private var imageSourceID
    @Environment(\.sizeCategory) private var sizeCategory
    @ScaledMetric(relativeTo: .caption) private var accessibilityPosterWidth: CGFloat = 116

    let shelf: HomeShelf
    let width: CGFloat
    let listingLink: AnyView?
    let openListing: (Listing) -> Void
    let makeDestination: (MediaEntry) -> AnyView
    let makeLinkDestination: (LinkValue) -> AnyView?
    let openURL: (URL) -> Void
    let applyFilter: ((FilterItem) -> Void)?

    private var posterWidth: CGFloat {
        let regularWidth = HomeLayoutMetrics.posterWidth(forWidth: width)
        guard sizeCategory.isAccessibilityCategory else { return regularWidth }
        return max(regularWidth, min(width - 32, accessibilityPosterWidth))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                if let title = shelf.component.title, !title.isEmpty {
                    Text(verbatim: title).font(.title3.weight(.bold)).fixedSize(horizontal: false, vertical: true)
                }
                if let subtitle = shelf.component.subtitle, !subtitle.isEmpty {
                    Text(verbatim: subtitle).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            if let listingLink {
                listingLink
            }
        }
        .padding(.horizontal, 16)
    }

    @ViewBuilder
    private var content: some View {
        switch shelf.style {
        case .posters:
            posters
        case .ranked:
            ranked
        case .updates:
            updates
        case .wide:
            wideCards
        case .tiles:
            tiles
        case .rows:
            rows
        }
    }

    private var posters: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 12) {
                ForEach(shelf.items) { item in
                    poster(item, width: posterWidth)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private var ranked: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 12) {
                ForEach(shelf.items.indices, id: \.self) { index in
                    let item = shelf.items[index]
                    NavigationLink(destination: makeDestination(item.entry)) {
                        VStack(alignment: .leading, spacing: 6) {
                            ZStack(alignment: .topLeading) {
                                artwork(item.cover, width: posterWidth, height: posterWidth * 1.5)
                                Text("Rank \(item.rank ?? index + 1)", comment: "Badge on a ranked poster showing the item's position in the shelf.")
                                    .font(.caption.weight(.bold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .background(.ultraThinMaterial, in: Capsule())
                                    .padding(6)
                            }
                            itemLabels(item, width: posterWidth)
                        }
                        .frame(width: posterWidth, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(HomeShelfTileButtonStyle())
                    .accessibilityLabel(rankAccessibility(item.rank ?? index + 1, item: item))
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private var rows: some View {
        columnedEntries(dividerInset: 88) { entryRow($0) }
    }

    private var updates: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            // Not lazy: an eager stack sized to its tallest card gives every card in the row the same height,
            // whether it lists one chapter or four.
            HStack(alignment: .top, spacing: 12) {
                ForEach(shelf.items) { item in
                    updateCard(item)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 16)
        }
    }

    private func updateCard(_ item: HomeShelfItem) -> some View {
        NavigationLink(destination: makeDestination(item.entry)) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    artwork(item.cover, width: 60, height: 90)
                    Text(verbatim: item.title).font(.headline)
                        .lineLimit(sizeCategory.isAccessibilityCategory ? nil : 2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !item.updates.isEmpty {
                    Divider()
                    updateRows(item)
                }
            }
            .padding(12)
            .frame(width: updateCardWidth, alignment: .topLeading)
            // Equal heights keep a row of cards even; at accessibility sizes, where one card fills the screen,
            // a short card keeps its own height instead of a large empty area.
            .frame(maxHeight: sizeCategory.isAccessibilityCategory ? nil : .infinity, alignment: .top)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(HomeShelfTileButtonStyle())
        .accessibilityElement(children: .combine)
    }

    /// Up to four updates. Outside accessibility sizes the fourth is dimmed and faded, hinting that the source lists more.
    private func updateRows(_ item: HomeShelfItem) -> some View {
        let fadesLastRow = !sizeCategory.isAccessibilityCategory
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(item.updates.indices, id: \.self) { index in
                if fadesLastRow && index == HomeShelfItem.maxUpdates - 1 {
                    updateRow(item.updates[index], entry: item.entry)
                        .opacity(0.5)
                        .mask(LinearGradient(stops: [.init(color: .black, location: 0.5), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
                } else {
                    updateRow(item.updates[index], entry: item.entry)
                }
            }
        }
    }

    private func updateRow(_ update: HomeShelfUpdate, entry: MediaEntry) -> some View {
        // At accessibility sizes the time moves under the chapter instead of squeezing beside it.
        let stacksTime = sizeCategory.isAccessibilityCategory
        return VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if let title = update.title {
                    Text(verbatim: title)
                        .lineLimit(stacksTime ? nil : 2)
                        .layoutPriority(1)
                } else if let number = update.number {
                    updateNumberLabel(number, entry: entry)
                        .layoutPriority(1)
                }
                if update.locked {
                    Image(systemName: "lock.fill")
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(Text("Locked", comment: "VoiceOver label for a chapter or episode the source has locked behind payment or early access."))
                }
                Spacer(minLength: 4)
                if !stacksTime, let date = update.date {
                    updateTime(date, stacked: false)
                }
            }
            if stacksTime, let date = update.date {
                updateTime(date, stacked: true)
            }
        }
        .font(.subheadline)
    }

    /// Beside a title the time never wraps: a long chapter title would otherwise squeeze it into a narrow column of
    /// characters and stretch every card in the row, so the title truncates instead. On its own line, at accessibility
    /// sizes, it wraps rather than running past the card.
    private func updateTime(_ date: Date, stacked: Bool) -> some View {
        Text(date.formatted(.relative(presentation: .named, unitsStyle: .abbreviated)))
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(stacked ? nil : 1)
            .fixedSize(horizontal: !stacked, vertical: false)
    }

    /// Phones show one card and a peek of the next; the cap keeps wider columns from stretching cards.
    private var updateCardWidth: CGFloat {
        sizeCategory.isAccessibilityCategory ? max(220, width - 56) : max(220, min(width - 56, 340))
    }

    /// Lays entries out in horizontal columns of three so a long shelf scrolls sideways instead of building a tall page.
    private func columnedEntries<Entry: View>(
        dividerInset: CGFloat,
        entry: @escaping (HomeShelfItem) -> Entry
    ) -> some View {
        let columns = (shelf.items.count + 2) / 3
        return ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 16) {
                ForEach(0..<columns, id: \.self) { column in
                    LazyVStack(spacing: 0) {
                        ForEach(0..<min(3, shelf.items.count - column * 3), id: \.self) { row in
                            entry(shelf.items[column * 3 + row])
                            if row < min(2, shelf.items.count - column * 3 - 1) { Divider().padding(.leading, dividerInset) }
                        }
                    }
                    .frame(width: max(220, min(width - 32, 360)), alignment: .topLeading)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private var wideCards: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 12) {
                if shelf.banners.isEmpty {
                    ForEach(shelf.items) { item in
                        wideCard(item)
                    }
                } else {
                    ForEach(shelf.banners) { card in
                        featuredWideCard(card)
                    }
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private func wideCard(_ item: HomeShelfItem) -> some View {
        NavigationLink(destination: makeDestination(item.entry)) {
            VStack(alignment: .leading, spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemBackground))
                    if let banner = item.banner {
                        remoteImage(banner, width: wideCardWidth, height: wideCardHeight, scaledToFill: true)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    } else if let cover = item.cover {
                        remoteImage(cover, width: wideCardWidth, height: wideCardHeight, scaledToFill: false).padding(12)
                    }
                }
                .frame(width: wideCardWidth, height: wideCardHeight)
                Text(verbatim: item.title).font(.headline)
                    .lineLimit(sizeCategory.isAccessibilityCategory ? nil : 2)
                    .multilineTextAlignment(.leading)
                if let caption = item.caption {
                    Text(verbatim: caption).font(.subheadline).foregroundStyle(.secondary)
                        .lineLimit(sizeCategory.isAccessibilityCategory ? nil : 2)
                }
            }
            .frame(width: wideCardWidth, alignment: .leading)
        }
        .buttonStyle(HomeShelfTileButtonStyle())
        .accessibilityLabel(entryAccessibility(item))
    }

    private func featuredWideCard(_ card: FeaturedCard) -> some View {
        NavigationLink(destination: makeDestination(card.entry)) {
            VStack(alignment: .leading, spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemBackground))
                    if let banner = card.banner.flatMap({ validURL($0.absoluteString) }) {
                        remoteImage(banner, width: wideCardWidth, height: wideCardHeight, scaledToFill: true)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    } else if let cover = card.cover.flatMap({ validURL($0.absoluteString) }) {
                        remoteImage(cover, width: wideCardWidth, height: wideCardHeight, scaledToFill: false).padding(12)
                    }
                }
                .frame(width: wideCardWidth, height: wideCardHeight)
                Text(verbatim: card.title).font(.headline)
                    .lineLimit(sizeCategory.isAccessibilityCategory ? nil : 2)
                    .multilineTextAlignment(.leading)
                if let tagline = card.tagline {
                    Text(verbatim: tagline).font(.subheadline).foregroundStyle(.secondary)
                        .lineLimit(sizeCategory.isAccessibilityCategory ? nil : 2)
                }
            }
            .frame(width: wideCardWidth, alignment: .leading)
        }
        .buttonStyle(HomeShelfTileButtonStyle())
        .accessibilityElement(children: .combine)
    }

    private var wideCardWidth: CGFloat { max(220, min(width * 0.72, 440)) }
    private var wideCardHeight: CGFloat { max(124, min(width * 0.405, 248)) }

    private var tiles: some View {
        // Phones keep two columns; wide layouts get columns wide enough for a whole genre word beside the icon,
        // so titles wrap between words instead of hyphenating.
        let columns = [GridItem(.adaptive(minimum: min(200, max(150, (width - 44) / 2))), spacing: 12, alignment: .top)]
        return LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
            ForEach(shelf.tiles) { tile in
                tileView(tile)
            }
        }
        .padding(.horizontal, 16)
    }

    @ViewBuilder
    private func tileView(_ tile: HomeShelfTile) -> some View {
        if let filter = tile.filter, let applyFilter {
            Button { applyFilter(filter) } label: { tileLabel(tile) }
                .buttonStyle(HomeShelfTileButtonStyle())
        } else if let value = tile.value, case .url(let text) = value, let url = validURL(text) {
            Button { openURL(url) } label: { tileLabel(tile) }
                .buttonStyle(HomeShelfTileButtonStyle())
        } else if let value = tile.value, case .listing(let listing) = value {
            Button { openListing(listing) } label: { tileLabel(tile) }
                .buttonStyle(HomeShelfTileButtonStyle())
        } else if let value = tile.value, let destination = makeLinkDestination(value) {
            NavigationLink(destination: destination) { tileLabel(tile) }
                .buttonStyle(HomeShelfTileButtonStyle())
        } else {
            tileLabel(tile)
                .accessibilityElement(children: .combine)
        }
    }

    private func tileLabel(_ tile: HomeShelfTile) -> some View {
        // A one-word title such as "Misunderstanding" has no place to wrap, so outside accessibility sizes it scales
        // down a little to stay whole instead of hyphenating. Titles with spaces wrap between words.
        let keepsWordWhole = !sizeCategory.isAccessibilityCategory && !tile.title.contains(where: \.isWhitespace)
        return HStack(spacing: 10) {
            if let image = tile.image {
                remoteImage(image, width: 56, height: 56, scaledToFill: true)
                    .frame(width: 56, height: 56)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                Image(systemName: tile.filter == nil ? "arrow.up.right" : "line.3.horizontal.decrease.circle")
                    .font(.title3)
                    .foregroundStyle(tile.accent.map(color) ?? Color.accentColor)
                    .frame(width: 28, height: 44)
                    .accessibilityHidden(true)
            }
            Text(verbatim: tile.title)
                .font(.body.weight(.medium))
                .multilineTextAlignment(.leading)
                .lineLimit(keepsWordWhole ? 1 : nil)
                .minimumScaleFactor(keepsWordWhole ? 0.7 : 1)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 68, alignment: .leading)
        .background((tile.accent.map(color) ?? Color(.secondarySystemBackground)).opacity(tile.accent == nil ? 1 : 0.12), in: RoundedRectangle(cornerRadius: 12))
        .contentShape(RoundedRectangle(cornerRadius: 12))
    }

    private func poster(_ item: HomeShelfItem, width: CGFloat) -> some View {
        NavigationLink(destination: makeDestination(item.entry)) {
            VStack(alignment: .leading, spacing: 6) {
                artwork(item.cover, width: width, height: width * 1.5)
                itemLabels(item, width: width)
            }
            .frame(width: width, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(HomeShelfTileButtonStyle())
        .accessibilityLabel(entryAccessibility(item))
    }

    private func itemLabels(_ item: HomeShelfItem, width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: item.title)
                .font(.caption.weight(.medium))
                .lineLimit(sizeCategory.isAccessibilityCategory ? nil : 2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: width, alignment: .leading)
            if let caption = item.caption {
                Text(verbatim: caption).font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(sizeCategory.isAccessibilityCategory ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: width, alignment: .leading)
            }
            if let rating = item.rating {
                Label(rating.formatted(.number.precision(.fractionLength(0...1))), systemImage: "star.fill")
                    .font(.caption2).foregroundStyle(.secondary)
                    .accessibilityLabel(String(localized: "Rating \(rating.formatted(.number.precision(.fractionLength(0...1)))) out of 10", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Accessibility label for an entry's rating, read as a number out of 10."))
            }
        }
    }

    private func entryRow(_ item: HomeShelfItem) -> some View {
        NavigationLink(destination: makeDestination(item.entry)) {
            HStack(alignment: .center, spacing: 12) {
                artwork(item.cover, width: 60, height: 90)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: item.title).font(.headline)
                        .lineLimit(sizeCategory.isAccessibilityCategory ? nil : 2)
                        .multilineTextAlignment(.leading)
                    if let caption = item.caption {
                        Text(verbatim: caption).font(.subheadline).foregroundStyle(.secondary)
                            .lineLimit(sizeCategory.isAccessibilityCategory ? nil : 2)
                    }
                    if let rating = item.rating {
                        Label(rating.formatted(.number.precision(.fractionLength(0...1))), systemImage: "star.fill")
                            .font(.caption).foregroundStyle(.secondary)
                            .accessibilityLabel(String(localized: "Rating \(rating.formatted(.number.precision(.fractionLength(0...1)))) out of 10", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Accessibility label for an entry's rating, read as a number out of 10."))
                    }
                }
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(HomeShelfTileButtonStyle())
        .accessibilityElement(children: .combine)
    }

    private func updateNumberLabel(_ number: Double, entry: MediaEntry) -> Text {
        let formatted = number.formatted(.number.precision(.fractionLength(0...2)))
        if entry.kind == .anime {
            return Text("Episode \(formatted)", comment: "Latest updated episode number in a source home shelf.")
        }
        return Text("Chapter \(formatted)", comment: "Latest updated chapter number in a source home shelf.")
    }

    private func artwork(_ url: URL?, width: CGFloat, height: CGFloat) -> some View {
        Group {
            if let url {
                remoteImage(url, width: width, height: height, scaledToFill: true)
            } else {
                RoundedRectangle(cornerRadius: 8).fill(Color(.tertiarySystemFill))
                    .overlay(Image(systemName: "book.closed").foregroundStyle(.secondary))
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        // Decorative: the combined row label already names the entry.
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func remoteImage(_ url: URL, width: CGFloat, height: CGFloat, scaledToFill: Bool) -> some View {
        LazyImage(request: coverRequests.request(url, pluginID: imageSourceID)) { state in
            if let image = state.image {
                if scaledToFill {
                    image.resizable().scaledToFill().frame(width: width, height: height).clipped()
                } else {
                    image.resizable().scaledToFit().frame(width: width, height: height)
                }
            } else {
                RoundedRectangle(cornerRadius: 8).fill(Color(.tertiarySystemFill))
                    .overlay(Image(systemName: "book.closed").foregroundStyle(.secondary))
                    .frame(width: width, height: height)
            }
        }
        .processors([.resize(width: max(120, width * 2))])
    }

    private func validURL(_ text: String) -> URL? {
        guard let url = URL(string: text), url.host != nil, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }

    private func color(_ rgb: UInt32) -> Color {
        Color(red: Double((rgb >> 16) & 255) / 255, green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }

    private func entryAccessibility(_ item: HomeShelfItem) -> String {
        if let caption = item.caption, let rating = item.rating {
            return String(
                localized: "\(item.title) (\(caption)), rating \(rating.formatted(.number.precision(.fractionLength(0...1)))) out of 10",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "VoiceOver label for a shelf entry with a caption and rating: its title, the caption, then the rating out of 10. The caption is source-provided content and must remain verbatim."
            )
        }
        if let caption = item.caption {
            return String(
                localized: "\(item.title) (\(caption))",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "VoiceOver label for a shelf entry with a caption: its title, then the caption. The caption is source-provided content and must remain verbatim."
            )
        }
        if let rating = item.rating {
            return String(localized: "\(item.title), rating \(rating.formatted(.number.precision(.fractionLength(0...1)))) out of 10", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "VoiceOver label for a shelf entry with a rating: its title, then the rating out of 10.")
        }
        return item.title
    }

    private func rankAccessibility(_ rank: Int, item: HomeShelfItem) -> String {
        let title = item.title
        let rating = item.rating.map { $0.formatted(.number.precision(.fractionLength(0...1))) }
        switch (item.caption, rating) {
        case let (caption?, rating?):
            return String(
                localized: "Rank \(rank), \(title) (\(caption)), rating \(rating) out of 10",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "VoiceOver label for a ranked entry with a caption and rating: its position, title, the caption, then the rating out of 10. The caption is source-provided content and must remain verbatim."
            )
        case let (caption?, nil):
            return String(
                localized: "Rank \(rank), \(title) (\(caption))",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "VoiceOver label for a ranked entry with a caption: its position, title, then the caption. The caption is source-provided content and must remain verbatim."
            )
        case let (nil, rating?):
            return String(localized: "Rank \(rank), \(title), rating \(rating) out of 10", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "VoiceOver label for a ranked entry with a rating: its position, title, then the rating out of 10.")
        case (nil, nil):
            return String(localized: "Rank \(rank), \(title)", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "VoiceOver label for a ranked entry without a rating: its position, then its title.")
        }
    }
}
private struct HomeShelfTileButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.72 : 1)
    }
}
