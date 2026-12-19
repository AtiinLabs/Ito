import SwiftUI
import UIKit
import NukeUI
import Nuke
import ito_runner

/// The featured carousel: a page per item with its artwork, title, actions and summary. It turns on its own timer,
/// which runs only while the carousel is visible, and waits a full interval after the person changes the page.
struct HomeHeroView<Destination: View>: View {
    let section: FeaturedSection
    let layoutMode: HomeLayoutMode
    let width: CGFloat
    let height: CGFloat
    /// The area the home shows, in the home's coordinate space. The carousel is on screen while it overlaps it.
    let viewport: CGSize
    let isOnScreen: Bool
    /// The "See all" link for the carousel's listing, when the source gave one.
    let seeAll: AnyView?
    let makeDestination: (MediaEntry, MediaDetailOpenIntent?) -> Destination

    @Environment(\.sourceCoverRequests) private var coverRequests
    @Environment(\.imageSourceID) private var imageSourceID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase
    @State private var selection = 0
    @State private var isVoiceOverRunning = UIAccessibility.isVoiceOverRunning
    @State private var measuredPageHeight: CGFloat = 0

    /// The tallest page measured so far; the metric height only until a page has been measured. Banner pages are
    /// shorter than cover pages, so a fixed floor would leave an empty band under them.
    private var pageHeight: CGFloat { measuredPageHeight > 0 ? measuredPageHeight : height }
    /// How far the wash reaches above the hero: enough to fill the status bar and the navigation bar, including
    /// iPad's tab bar above the title.
    private static var underBarReach: CGFloat { 160 }

    private struct PageHeightKey: PreferenceKey {
        static var defaultValue: CGFloat { 0 }
        static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
            value = max(value, nextValue())
        }
    }

    private var itemIDs: [MediaEntryIdentity] { section.items.map(\.id) }
    private var selectedIndex: Int { section.items.isEmpty ? 0 : min(selection, section.items.count - 1) }
    private var selectedCard: FeaturedCard? { section.items.indices.contains(selectedIndex) ? section.items[selectedIndex] : nil }
    private var carouselSelection: Binding<Int> {
        Binding(get: { selectedIndex }, set: { select($0) })
    }
    private var hasValidInterval: Bool {
        guard let interval = section.autoAdvance else { return false }
        return interval.isFinite && (2...60).contains(interval)
    }

    private struct AutoAdvanceKey: Equatable {
        let ids: [MediaEntryIdentity]
        let selection: Int
        let interval: TimeInterval?
        let enabled: Bool
    }

    private var autoAdvanceKey: AutoAdvanceKey {
        AutoAdvanceKey(
            ids: itemIDs,
            selection: selectedIndex,
            interval: section.autoAdvance,
            enabled: section.items.count > 1 && hasValidInterval && !reduceMotion
                && !dynamicTypeSize.isAccessibilitySize && !isVoiceOverRunning && scenePhase == .active && isOnScreen
        )
    }

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize, let card = selectedCard {
                accessibilityHero(card)
            } else if layoutMode == .wide {
                wideHero
            } else {
                compactHero
            }
        }
        .frame(minWidth: width, idealWidth: width, maxWidth: width,
               minHeight: dynamicTypeSize.isAccessibilitySize ? height : pageHeight,
               maxHeight: dynamicTypeSize.isAccessibilitySize ? nil : pageHeight,
               alignment: .center)
        // One wash for the whole spotlight, behind the carousel rather than inside each page. Scroll content
        // has no safe area to ignore, so the wash is drawn taller than the hero and shifted up past the content's
        // top edge, into the area the scroll view shows under the see-through navigation and status bars. It scrolls
        // away with the hero.
        .background {
            GeometryReader { proxy in
                heroBackdrop
                    .frame(width: proxy.size.width, height: proxy.size.height + Self.underBarReach)
                    .offset(y: -Self.underBarReach)
            }
        }
        // The carousel only lays out nearby pages, so the tallest one measured so far wins; swiping onto a shorter
        // page never shrinks the hero. A new set of items, width or text size measures again.
        .onPreferenceChange(PageHeightKey.self) { value in
            if value > measuredPageHeight { measuredPageHeight = value }
        }
        .onChange(of: width) { _ in measuredPageHeight = 0 }
        .onChange(of: dynamicTypeSize) { _ in measuredPageHeight = 0 }
        .accessibilityAdjustableAction { direction in
            guard section.items.count > 1 else { return }
            switch direction {
            case .increment: select((selectedIndex + 1) % section.items.count)
            case .decrement: select((selectedIndex + section.items.count - 1) % section.items.count)
            default: break
            }
        }
        .accessibilityValue(String(localized: "Item \(selectedIndex + 1) of \(section.items.count)", bundle: AppLocalization.bundle, locale: AppLocalization.locale,
                                   comment: "Accessibility value for the featured carousel: which item is shown out of how many."))
        .background {
            GeometryReader { proxy in
                Color.clear.preference(
                    key: HomeHeroVisibilityKey.self,
                    value: proxy.frame(in: .named(HomeLayoutMetrics.coordinateSpaceName))
                        .intersects(CGRect(origin: .zero, size: viewport))
                )
            }
        }
        .onChange(of: itemIDs) { ids in
            measuredPageHeight = 0
            if let previousID = previousSelectedID, let newIndex = ids.firstIndex(of: previousID) {
                selection = newIndex
            } else {
                selection = min(selection, max(ids.count - 1, 0))
            }
            previousSelectedID = ids.indices.contains(selection) ? ids[selection] : nil
        }
        .onReceive(NotificationCenter.default.publisher(for: UIAccessibility.voiceOverStatusDidChangeNotification)) { _ in
            isVoiceOverRunning = UIAccessibility.isVoiceOverRunning
        }
        .task(id: autoAdvanceKey) {
            guard autoAdvanceKey.enabled, let interval = section.autoAdvance, interval.isFinite,
                  (2...60).contains(interval) else { return }
            do {
                try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            } catch {
                return
            }
            guard !Task.isCancelled, section.items.count > 1 else { return }
            withAnimation(.easeInOut) { select((selectedIndex + 1) % section.items.count) }
        }
    }

    @State private var previousSelectedID: MediaEntryIdentity?

    private func select(_ index: Int) {
        selection = index
        previousSelectedID = section.items.indices.contains(index) ? section.items[index].id : nil
    }

    private func accessibilityHero(_ card: FeaturedCard) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                if section.items.count > 1 { pageProgress }
                Spacer()
                if let seeAll { seeAll }
            }
            if let banner = card.banner {
                bannerSpotlight(banner, maxHeight: spotlightBannerHeight)
            } else {
                coverSpotlight(card)
            }
            titleBlock(card)
            actions(card)
            summary(card)
            if section.items.count > 1 {
                // Stacked full width: at these sizes two buttons side by side break their words mid-syllable.
                VStack(spacing: 10) {
                    Button {
                        select((selectedIndex + section.items.count - 1) % section.items.count)
                    } label: {
                        Text(String(localized: "Previous", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Featured carousel control: shows the previous item."))
                            .frame(maxWidth: .infinity)
                    }
                    Button {
                        select((selectedIndex + 1) % section.items.count)
                    } label: {
                        Text(String(localized: "Next", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Featured carousel control: shows the next item."))
                            .frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(20)
        .frame(width: width, alignment: .leading)
    }

    private var compactHero: some View {
        TabView(selection: carouselSelection) {
            ForEach(section.items.indices, id: \.self) { index in
                if let card = section.items[safe: index] {
                    compactPage(card).tag(index)
                }
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
    }

    private func compactPage(_ card: FeaturedCard) -> some View {
        VStack(spacing: 12) {
            if let banner = card.banner {
                bannerSpotlight(banner, maxHeight: spotlightBannerHeight)
            } else {
                coverSpotlight(card)
            }
            titleBlock(card)
            actions(card)
            HStack {
                if section.items.count > 1 { pageProgress }
                Spacer(minLength: 8)
                if let seeAll { seeAll }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity)
        .fixedSize(horizontal: false, vertical: true)
        .background {
            GeometryReader { proxy in
                Color.clear.preference(key: PageHeightKey.self, value: proxy.size.height)
            }
        }
        .frame(width: width, height: pageHeight, alignment: .top)
    }

    /// The selected item's wash. Changing pages cross-fades it (instantly with Reduce Motion), and Reduce
    /// Transparency leaves the plain background.
    private var heroBackdrop: some View {
        ZStack {
            if !reduceTransparency, let card = selectedCard {
                backdrop(for: card)
                    .id(selectedIndex)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: selectedIndex)
        .accessibilityHidden(true)
    }

    /// The selected item's wash. A wide layout washes its banner or backdrop. Every other page washes its banner,
    /// else its cover. A banner's transparent frame edges pick up the wash.
    @ViewBuilder
    private func backdrop(for card: FeaturedCard) -> some View {
        if layoutMode == .wide, !dynamicTypeSize.isAccessibilitySize, let art = card.banner ?? card.backdrop {
            artworkWash(art, blur: 34, opacity: 1, veil: 0.48)
        } else if let art = card.banner ?? card.cover {
            artworkWash(art, blur: 40, opacity: 0.4, veil: 0)
        }
    }

    /// Blurred artwork sized to the area behind the spotlight. It fades into the shelves through transparency, not
    /// a painted gradient, so it never ends in a visible edge; the clear base keeps the fade on this area rather than
    /// on the larger filled artwork that overflows it.
    private func artworkWash(_ url: URL, blur: CGFloat, opacity: Double, veil: Double) -> some View {
        Color.clear
            .overlay { FeaturedArtwork(url: url, processingWidth: width).blur(radius: blur) }
            .clipped()
            .overlay(Color(.systemBackground).opacity(veil))
            .opacity(opacity)
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: 0.4),
                        .init(color: .clear, location: 1)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
    }

    private func coverSpotlight(_ card: FeaturedCard) -> some View {
        let posterWidth = min(width * 0.385, 150)
        return Group {
            if let cover = card.cover {
                poster(cover, width: posterWidth)
                    .shadow(color: .black.opacity(0.25), radius: 14, y: 8)
            } else {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color(.secondarySystemBackground))
                    .frame(width: posterWidth, height: posterWidth * 1.5)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: posterWidth * 1.5)
        .padding(.vertical, 4)
    }

    /// The phone and accessibility spotlight cap. A banner keeps its aspect ratio below this height.
    private var spotlightBannerHeight: CGFloat { min(height * 0.48, 280) }

    /// A source banner shown whole. Its transparent frame edges show the page wash behind it.
    private func bannerSpotlight(_ banner: URL, maxHeight: CGFloat, alignment: Alignment = .center) -> some View {
        FeaturedBanner(url: banner, processingWidth: width * 2)
            .frame(maxWidth: .infinity, maxHeight: maxHeight, alignment: alignment)
            .shadow(color: .black.opacity(0.25), radius: 12, y: 6)
            .accessibilityHidden(true)
    }

    private func wideHeroPage(_ card: FeaturedCard) -> some View {
        // With a banner, the main column leads with it at full width and the text follows; Up Next stays at the top.
        // Without one, the poster sits beside the text and everything centres vertically.
        HStack(alignment: card.banner == nil ? .center : .top, spacing: 28) {
            VStack(alignment: .leading, spacing: 20) {
                if let banner = card.banner {
                    bannerSpotlight(banner, maxHeight: min(height * 0.62, 300), alignment: .leading)
                }
                HStack(alignment: .center, spacing: 28) {
                    if card.banner == nil, let cover = card.cover {
                        poster(cover, width: min(height * 0.55 * 2 / 3, 280))
                            .shadow(color: .black.opacity(0.24), radius: 14, y: 8)
                    }
                    VStack(alignment: .leading, spacing: 14) {
                        HStack {
                            if section.items.count > 1 { pageProgress }
                            Spacer()
                            if let seeAll { seeAll }
                        }
                        titleBlock(card)
                        actions(card)
                        summary(card)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if width >= 900 { upNext }
        }
        .padding(.horizontal, 40)
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background {
            GeometryReader { proxy in
                Color.clear.preference(key: PageHeightKey.self, value: proxy.size.height)
            }
        }
        .frame(width: width, height: pageHeight)
    }

    private var wideHero: some View {
        TabView(selection: carouselSelection) {
            ForEach(section.items.indices, id: \.self) { index in
                if let card = section.items[safe: index] {
                    wideHeroPage(card).tag(index)
                }
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
    }

    private var upNext: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(String(localized: "Up Next", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Heading for other featured titles available in this carousel."))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(section.items.indices.filter { $0 != selectedIndex }.prefix(4), id: \.self) { index in
                Button { withAnimation(reduceMotion ? nil : .easeInOut) { select(index) } } label: {
                    HStack(spacing: 10) {
                        if let cover = section.items[index].cover {
                            poster(cover, width: 42)
                        } else if let banner = section.items[index].banner {
                            FeaturedBanner(url: banner, processingWidth: 144)
                                .frame(width: 72)
                                .accessibilityHidden(true)
                        }
                        Text(verbatim: section.items[index].title)
                            .font(.subheadline.weight(.medium))
                            .multilineTextAlignment(.leading)
                            .lineLimit(2)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(width: min(max(width * 0.2, 180), 260), alignment: .leading)
    }

    private func poster(_ url: URL, width posterWidth: CGFloat) -> some View {
        FeaturedCover(url: url, width: posterWidth)
            .frame(width: posterWidth, height: posterWidth * 1.5)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .accessibilityHidden(true)
    }

    private func titleBlock(_ card: FeaturedCard) -> some View {
        VStack(alignment: layoutMode == .narrow ? .center : .leading, spacing: 6) {
            if let badge = card.badge { badgeView(badge, tint: tint(card)) }
            titleView(card)
            if let tagline = card.tagline, !tagline.isEmpty {
                Text(verbatim: tagline).font(.subheadline.italic()).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            factsView(card)
        }
        .accessibilityElement(children: .combine)
        .multilineTextAlignment(layoutMode == .narrow ? .center : .leading)
        .frame(maxWidth: .infinity, alignment: layoutMode == .narrow ? .center : .leading)
    }

    @ViewBuilder
    private func titleView(_ card: FeaturedCard) -> some View {
        if let logo = card.logo {
            LazyImage(request: coverRequests.request(logo, pluginID: imageSourceID)) { state in
                if let image = state.image {
                    image.resizable().scaledToFit()
                        .frame(maxWidth: min(width * 0.7, 360), maxHeight: 84, alignment: .leading)
                        .accessibilityLabel(Text(verbatim: card.title))
                } else { titleText(card) }
            }
            .processors([.resize(width: 720)])
        } else { titleText(card) }
    }

    private func titleText(_ card: FeaturedCard) -> some View {
        Text(verbatim: card.title)
            .font(layoutMode == .narrow && !dynamicTypeSize.isAccessibilitySize ? .title2.weight(.bold) : .largeTitle.weight(.bold))
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 3)
            .fixedSize(horizontal: false, vertical: true)
            .layoutPriority(2)
    }

    @ViewBuilder
    private func factsView(_ card: FeaturedCard) -> some View {
        if card.chips.isEmpty {
            metadata(card)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(card.chips.indices, id: \.self) { index in
                        chipText(card.chips[index], kind: card.entry.kind)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(Capsule().fill(Color(.secondarySystemBackground)))
                    }
                }
            }
        }
    }

    private func chipText(_ chip: FeaturedChipDisplay, kind: MediaKind) -> Text {
        switch chip {
        case .year(let year): return Text(verbatim: String(year))
        case .rating(let score): return Text(verbatim: "★ " + score.formatted(.number.precision(.fractionLength(1))))
        case .units(let count): return Text(verbatim: unitText(count, kind: kind))
        case .genre(let text), .format(let text), .text(let text): return Text(verbatim: text)
        }
    }

    private func badgeView(_ badge: FeaturedBadgeDisplay, tint: Color) -> some View {
        Text(verbatim: badgeText(badge))
            .font(.caption.weight(.semibold)).foregroundStyle(.primary)
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(Capsule().fill(tint.opacity(0.16)))
    }

    private func badgeText(_ badge: FeaturedBadgeDisplay) -> String {
        switch badge {
        case .new: return String(localized: "New", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Featured badge: the series was added to the source recently.")
        case .trending(let rank):
            if let rank { return String(localized: "Trending #\(rank)", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Featured badge: the series is trending, with its rank on the source.") }
            return String(localized: "Trending", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Featured badge: the series is trending on the source.")
        case .popular: return String(localized: "Popular", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Featured badge: the series is among the most popular on the source.")
        case .updated: return String(localized: "Updated", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Featured badge: the series has new units since the source last changed it.")
        case .custom(let label): return label
        }
    }

    private var pageProgress: some View {
        HStack(spacing: 8) {
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.2))
                    Capsule().fill(Color.primary)
                        .frame(width: proxy.size.width * CGFloat(selectedIndex + 1) / CGFloat(max(section.items.count, 1)))
                }
            }
            .frame(width: 48, height: 5)
            Text(String(localized: "\(selectedIndex + 1) of \(section.items.count)", bundle: AppLocalization.bundle, locale: AppLocalization.locale,
                        comment: "Compact page indicator: the selected featured item and total item count."))
                .font(.caption.monospacedDigit()).foregroundStyle(.primary)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .accessibilityHidden(true)
    }

    private func metadata(_ card: FeaturedCard) -> some View {
        var parts: [String] = []
        if let status = card.status { parts.append(status) }
        parts.append(contentsOf: card.genres.prefix(2))
        if let count = card.unitCount { parts.append(unitText(count, kind: card.entry.kind)) }
        return HStack(spacing: 6) {
            ForEach(parts.indices, id: \.self) { index in
                if index > 0 { Text(verbatim: "·") }
                Text(verbatim: parts[index])
            }
        }
        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// A teaser, not the whole synopsis: sources often append credits or translation lists after the story. Line
    /// breaks fold into spaces so blank lines do not use up the limit; larger text sizes get more lines.
    @ViewBuilder
    private func summary(_ card: FeaturedCard) -> some View {
        if let summary = card.summary, !summary.isEmpty {
            Text(verbatim: summary.split(whereSeparator: \.isNewline).joined(separator: " "))
                .font(.subheadline).foregroundStyle(.secondary)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 8 : 4)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func actions(_ card: FeaturedCard) -> some View {
        HStack(spacing: 12) {
            NavigationLink(destination: makeDestination(card.entry, primaryIntent(card))) {
                Text(verbatim: primaryTitle(card)).font(.headline).foregroundColor(primaryForeground(card))
                    .padding(.horizontal, 20).padding(.vertical, 11)
                    .background(Capsule().fill(tint(card)))
            }
            NavigationLink(destination: makeDestination(card.entry, .save)) {
                Image(systemName: "plus").font(.headline).foregroundColor(.primary)
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(Color(.secondarySystemBackground)))
            }
            .accessibilityLabel(String(localized: "Add to Library", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Featured carousel button: adds the shown series to the library."))
        }
        .buttonStyle(.plain)
    }

    private func primaryIntent(_ card: FeaturedCard) -> MediaDetailOpenIntent? {
        switch card.action {
        case .start: return .resume(preferredScanlator: nil)
        case .details: return nil
        }
    }

    private func primaryTitle(_ card: FeaturedCard) -> String {
        switch card.action {
        case .start: return startTitle(for: card.entry.kind)
        case .details: return String(localized: "View Details", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Featured carousel button: opens the series' details.")
        }
    }

    private func tint(_ card: FeaturedCard) -> Color {
        card.accent.map { Color(featuredRGB: $0) } ?? Color.accentColor
    }

    /// Source accents are kept only when white reads on them. The app accent is light in Dark Mode, so its label
    /// uses the background color instead: white in Light Mode, near black in Dark Mode.
    private func primaryForeground(_ card: FeaturedCard) -> Color {
        card.accent == nil ? Color(.systemBackground) : .white
    }

    private func startTitle(for kind: MediaKind) -> String {
        switch kind {
        case .anime: return String(localized: "Start Watching", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Featured carousel button: opens the anime series at its first unwatched episode.")
        case .manga, .novel: return String(localized: "Start Reading", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Featured carousel button: opens the series at its first unread chapter.")
        }
    }

    private func unitText(_ count: Int, kind: MediaKind) -> String {
        switch kind {
        case .anime: return String(localized: "\(count) episodes", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Featured carousel metadata: how many episodes the source lists.")
        case .manga, .novel: return String(localized: "\(count) chapters", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Featured carousel metadata: how many chapters the source lists.")
        }
    }
}

private struct FeaturedCover: View {
    let url: URL
    let width: CGFloat

    @Environment(\.sourceCoverRequests) private var coverRequests
    @Environment(\.imageSourceID) private var imageSourceID

    var body: some View {
        LazyImage(request: coverRequests.request(url, pluginID: imageSourceID)) { state in
            if let image = state.image {
                image.resizable().scaledToFit()
                    .frame(width: width, height: width * 1.5)
            } else {
                Color.gray.opacity(0.3)
            }
        }
        .processors([.resize(width: width * 2)])
        .frame(width: width, height: width * 1.5)
    }
}

/// A source banner shown whole at its own aspect ratio and never cropped. Its rounded corners clip the fitted
/// artwork itself, so they follow the banner rather than the frame it is centered in.
private struct FeaturedBanner: View {
    let url: URL
    let processingWidth: CGFloat

    @Environment(\.sourceCoverRequests) private var coverRequests
    @Environment(\.imageSourceID) private var imageSourceID

    /// The typical aspect of a source banner. The placeholder takes it so the page keeps its shape while loading.
    private static let placeholderAspectRatio: CGFloat = 2.6

    var body: some View {
        LazyImage(request: coverRequests.request(url, pluginID: imageSourceID)) { state in
            if let image = state.image {
                image.resizable().scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            } else {
                Color.gray.opacity(0.3)
                    .aspectRatio(Self.placeholderAspectRatio, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            }
        }
        .processors([.resize(width: processingWidth)])
    }
}

private extension Collection {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

/// A plugin image through the source's cover pipeline, filling its frame. The caller frames and clips it.
struct FeaturedArtwork: View {
    let url: URL
    let processingWidth: CGFloat

    @Environment(\.sourceCoverRequests) private var coverRequests
    @Environment(\.imageSourceID) private var imageSourceID

    var body: some View {
        LazyImage(request: coverRequests.request(url, pluginID: imageSourceID)) { state in
            if let image = state.image {
                image.resizable().scaledToFill()
            } else {
                Color.gray.opacity(0.3)
            }
        }
        .processors([.resize(width: processingWidth)])
        .clipped()
    }
}

private extension Color {
    /// A `0xRRGGBB` color from the SDK.
    init(featuredRGB rgb: UInt32) {
        self.init(
            red: Double((rgb >> 16) & 0xFF) / 255,
            green: Double((rgb >> 8) & 0xFF) / 255,
            blue: Double(rgb & 0xFF) / 255
        )
    }
}

/// Whether the carousel overlaps the home's visible area. Reported only when it changes, so scrolling does not
/// re-render the home.
struct HomeHeroVisibilityKey: PreferenceKey {
    static let defaultValue = true

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = nextValue()
    }
}
