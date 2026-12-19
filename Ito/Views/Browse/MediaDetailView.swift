import Nuke
import NukeUI
import SwiftUI
import ito_runner

private struct NavTitleVisibilityKey: PreferenceKey {
    static var defaultValue: Bool = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = nextValue()
    }
}

struct MediaDetailView<M: MediaDisplayable>: View {
    @StateObject var viewModel: MediaDetailViewModel<M>
    private let trackingViewFactory: TrackingViewFactory
    private let readerViewFactory: MediaDetailReaderViewFactory
    private let categoryHistoryViewFactory: CategoryHistoryViewFactory
    private let signIn: PluginSignInSheets
    @Environment(\.sourceCoverRequests) private var coverRequests

    @State private var showNavTitle = false
    @State private var sampledArtwork: (url: URL, colors: ThemeColors?)?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// The saved-copy presentation the download sheet actually displayed, so its dismissal reports that one.
    @State private var displayedAlternativeID: UUID?
    @State var replacementPreview: DownloadReplacementPreview?
    @State var markPreviousRequest: MarkPreviousRequest<M.Chapter>?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.layoutDirection) private var layoutDirection

    init(
        viewModel: MediaDetailViewModel<M>,
        trackingViewFactory: TrackingViewFactory,
        readerViewFactory: MediaDetailReaderViewFactory,
        categoryHistoryViewFactory: CategoryHistoryViewFactory,
        signIn: PluginSignInSheets
    ) {
        self._viewModel = StateObject(wrappedValue: viewModel)
        self.trackingViewFactory = trackingViewFactory
        self.readerViewFactory = readerViewFactory
        self.categoryHistoryViewFactory = categoryHistoryViewFactory
        self.signIn = signIn
    }

    var body: some View {
        lifecycleContent
            .environment(\.imageSourceID, viewModel.pluginID)
    }

    private var lifecycleContent: some View {
        presentationContent
            .task {
                viewModel.start()
            }
            .task(id: viewModel.serverActionsProbeID) {
                // The source's server offers load once the series' chapters are known, and again when they change.
                guard viewModel.serverActionsProbeID != nil else { return }
                await viewModel.probeServerActions()
            }
            .paneLifecycle(
                owner: viewModel,
                onAppear: { viewModel.appear() },
                onDisappear: { viewModel.disappear() }
            )
            .refreshable {
                await viewModel.refresh()
            }
            .onChange(of: viewModel.relinkDownloadsNotice) { message in
                // Announced once when a relink produces the notice; the banner reappearing after a reload
                // or a pushed screen is not news.
                if let message {
                    UIAccessibility.post(notification: .announcement, argument: message)
                }
            }
            .onChange(of: scenePhase) { phase in
                if phase != .active {
                    viewModel.cancelGroupSwitch()
                    viewModel.cancelDownloadedAlternatives()
                }
            }
    }

    private var automaticRuleSheetBinding: Binding<SubscriptionRulePresentation?> {
        Binding(
            get: { viewModel.automaticRule.presentation },
            set: { if $0 == nil { viewModel.automaticRule.dismiss() } }
        )
    }

    private var presentationContent: some View {
        navigationContent
            .sheet(isPresented: $viewModel.showSignIn, onDismiss: { viewModel.retryDetailLoad() }) {
                if let target = signIn.target(pluginID: viewModel.pluginID) {
                    signIn.sheet(for: target)
                }
            }
            .sheet(item: trackerSheetBinding) { intent in
                trackerSheet(for: intent)
            }
            .fullScreenCover(item: readerDestinationBinding) { destination in
                readerViewFactory.destination(for: destination)
            }
            .sheet(item: categoryAssignmentBinding) { intent in
                categoryHistoryViewFactory.makeCategoryAssignmentSheet(itemID: intent.itemID)
            }
            .sheet(item: relinkPresentationBinding) { _ in
                relinkSearchSheet
            }
            .sheet(item: automaticRuleSheetBinding) { _ in
                SubscriptionRuleSheet(model: viewModel.automaticRule)
            }
            .sheet(item: downloadSheetBinding, onDismiss: downloadSheetDidDismiss) { sheet in
                downloadSheetContent(sheet)
                    // Only a sheet that was shown reports its dismissal; the model waits for that and no other.
                    .onAppear { viewModel.downloadBatch.downloadSheetDidAppear() }
            }
            .sheet(item: $markPreviousRequest) { request in
                MarkPreviousPreviewSheet(preview: request.preview, loadSyncStatus: { await viewModel.readSyncStatus() }) {
                    Task { await viewModel.markPreviousAsRead(before: request.chapter) }
                    markPreviousRequest = nil
                } onCancel: {
                    markPreviousRequest = nil
                }
            }
            .confirmationDialog(
                String(localized: "Use Metered Data?", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Confirmation for one download batch on cellular or a hotspot"),
                isPresented: Binding(
                    get: { viewModel.downloadBatch.meteredPrompt != nil },
                    // The dialog hides itself while a button's action is still to run: that action resolves the
                    // batch it presented, so only Cancel drops it.
                    set: { if !$0 { viewModel.downloadBatch.hideMeteredPrompt() } }
                ),
                titleVisibility: .visible,
                presenting: viewModel.downloadBatch.meteredPrompt
            ) { prompt in
                Button(String(localized: "Use Metered Data for This Batch", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Grants cellular permission only to this exact download batch")) {
                    viewModel.downloadBatch.resolveMeteredPrompt(prompt.id, useMeteredData: true)
                }
                Button(String(localized: "Queue and Wait for Wi-Fi", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Queues downloads without cellular permission")) {
                    viewModel.downloadBatch.resolveMeteredPrompt(prompt.id, useMeteredData: false)
                }
                Button("Cancel", role: .cancel) { viewModel.downloadBatch.cancelMeteredPrompt() }
            } message: { _ in
                Text("This batch may use cellular data or a personal hotspot while the app stays in the foreground. Other downloads and prefetching are not approved.", comment: "Scope of temporary metered download permission")
            }
            .alert(
                String(localized: "Switch groups?", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Reader consent title: open one exact upload from another translation group"),
                // The buttons decide: a setter that cancelled could run before Continue's action.
                isPresented: Binding(get: { viewModel.groupSwitchConsent != nil }, set: { _ in }),
                presenting: viewModel.groupSwitchConsent
            ) { consent in
                Button(String(localized: "Open This Upload", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Reader consent alert button: opens the one upload from another translation group, for this reading only")) { viewModel.confirmGroupSwitch(consent.id) }
                Button("Cancel", role: .cancel) { viewModel.cancelGroupSwitch() }
            } message: { consent in
                Text(consent.message)
            }
            .alert(
                replacementPreview?.title ?? String(localized: "Replace download", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                isPresented: Binding(
                    get: { replacementPreview != nil },
                    set: { if !$0 { replacementPreview = nil } }
                ),
                presenting: replacementPreview
            ) { preview in
                Button(preview.title) { viewModel.confirmReplacement(preview) }
                Button("Cancel", role: .cancel) {}
            } message: { preview in
                Text(preview.message)
            }
            .paneHold(
                viewModel.showSignIn
                    || viewModel.trackerSheetIntent != nil
                    || viewModel.readerDestination != nil
                    || viewModel.categoryAssignmentIntent != nil
                    || viewModel.relinkPresentation != nil
                    || viewModel.automaticRule.presentation != nil
                    || viewModel.downloadSheet != nil
                    || viewModel.downloadBatch.meteredPrompt != nil
                    || viewModel.groupSwitchConsent != nil
                    || replacementPreview != nil
                    || viewModel.serverActions.picker != nil
            )
    }

    @ViewBuilder
    private var navigationContent: some View {
        if #available(iOS 16.0, *) {
            navigationPresentation
        } else {
            navigationPresentation
        }
    }

    private var navigationPresentation: some View {
        screenContent
            .animation(.easeIn(duration: 0.6), value: viewModel.theme)
            .onPreferenceChange(NavTitleVisibilityKey.self) { hidden in
                withAnimation(.easeInOut(duration: 0.18)) {
                    showNavTitle = hidden
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .navigationTitle(showNavTitle ? viewModel.media.title : "")
            .confirmationDialog(
                String(localized: "On the Server", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Title of the list of actions the server offers for chapters; they run on the server, not on this iPhone"),
                isPresented: Binding(
                    get: { viewModel.serverActions.picker != nil },
                    set: { if !$0 { viewModel.serverActions.dismissPicker() } }
                ),
                titleVisibility: .visible,
                presenting: viewModel.serverActions.picker
            ) { picker in
                ForEach(picker.actions, id: \.id) { action in
                    Button(action.title, role: action.risk == .destructive ? .destructive : nil) {
                        Task { await viewModel.serverActions.perform(actionID: action.id, target: picker.target) }
                    }
                    .disabled(!action.enabled)
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("These actions run on your server. They don't change this iPhone.", comment: "Message above the list of server actions for chapters: the actions run on the server, not on this device")
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { selectionBar }
    }

    private var screenContent: some View {
        mediaScroll.background {
            SeriesArtworkAtmosphere(theme: artworkTheme)
                .ignoresSafeArea(.container, edges: .vertical)
                .allowsHitTesting(false)
        }
    }

    private var mediaScroll: some View {
        WidthClassReader { widthClass, size in
            switch MediaDetailLayout.make(widthClass: widthClass, width: size.width) {
            case .singleColumn:
                singleColumnScroll
            case .twoColumns(let leadingWidth):
                twoColumnContent(leadingWidth: leadingWidth)
            }
        }
        // The tag row scrolls sideways and would draw into the trailing inset, under iOS 27's side tab pill.
        .clipShape(TrailingEdgeClip(layoutDirection: layoutDirection))
    }

    private var singleColumnScroll: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 0) {
                heroHeader
                detailControls
                chapterSection
            }
        }
    }

    /// The header and controls scroll in their own column, and the chapters scroll beside them, so a wide window
    /// shows both at once. The columns are sized from the width GeometryReader gives, so an unfolded or rotated
    /// window reflows without reading the screen.
    private func twoColumnContent(leadingWidth: CGFloat) -> some View {
        HStack(alignment: .top, spacing: 0) {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 0) {
                    heroHeader
                    detailControls
                }
            }
            .frame(width: leadingWidth)

            Divider()

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 0) {
                    chapterSection
                }
                .padding(.top, 12)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var artworkTheme: ThemeColors? {
        if let sampledArtwork, sampledArtwork.url == viewModel.media.cover.flatMap({ URL(string: $0) }) {
            return sampledArtwork.colors
        }
        return viewModel.theme
    }

    private var heroHeader: some View {
        SharedHeroHeader(
            title: viewModel.media.title,
            coverURL: viewModel.media.cover,
            authorOrStudio: viewModel.media.studios?.joined(separator: ", ")
                ?? viewModel.media.authors?.joined(separator: ", "),
            statusLabel: viewModel.media.displayStatus,
            sourceLabel: viewModel.sourceName,
            sourcePluginID: viewModel.pluginID,
            onImageLoaded: viewModel.heroImageLoaded,
            onArtworkColors: { url, colors in
                guard url == viewModel.media.cover.flatMap({ URL(string: $0) }) else { return }
                sampledArtwork = (url, colors)
            }
        ) {
            heroActions
        }
        .background(
            GeometryReader { geometry in
                Color.clear.preference(
                    key: NavTitleVisibilityKey.self,
                    value: geometry.frame(in: .global).maxY < 0
                )
            }
        )
    }

    /// Resume spans the width; Save and Track share the row below at equal widths.
    private var heroActions: some View {
        VStack(alignment: .leading, spacing: 10) {
            if showsResumeAction {
                Button {
                    viewModel.resumeReading()
                } label: {
                    Label(resumeTitle, systemImage: resumeIcon)
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                }
                .itoProminentButtonStyle()
                .controlSize(.large)
            }
            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: 10) { secondaryHeroActions }
            } else {
                HStack(spacing: 10) { secondaryHeroActions }
            }
        }
    }

    @ViewBuilder
    private var secondaryHeroActions: some View {
        Button {
            Task { await viewModel.toggleSave() }
        } label: {
            Label {
                Text(viewModel.isSaved ? "Saved" : "Save")
            } icon: {
                Image(systemName: viewModel.isSaved ? "bookmark.fill" : "bookmark")
            }
            .font(.subheadline.weight(.semibold))
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        .tint(.primary)

        if viewModel.isTrackingAvailable {
            Button {
                viewModel.openTrackerSheet()
            } label: {
                Label(
                    viewModel.isTracked ? "Tracking" : "Track",
                    systemImage: viewModel.isTracked ? "checkmark.circle.fill" : "arrow.triangle.2.circlepath"
                )
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .tint(viewModel.isTracked ? .accentColor : .primary)
        }
    }

    private var showsResumeAction: Bool {
        guard viewModel.resumeChapter != nil else { return false }
        switch viewModel.detailLoadState {
        case .idle, .loading: return false
        case .content, .failure, .savedOnly: return true
        }
    }

    private var detailControls: some View {
        SharedDetailContent(
            tags: viewModel.media.tags,
            cleanDescription: viewModel.media.description?.strippingHTML()
        )
    }

    private func trackerSheet(
        for intent: MediaDetailTrackerSheetIntent
    ) -> TrackerSheetOrchestrator {
        trackingViewFactory.makeTrackerSheet(
            mediaIdentity: intent.mediaIdentity,
            title: intent.title,
            isAnime: intent.isAnime
        ) { _, progress, _ in
            viewModel.trackerDidSave(progress: progress)
        }
    }

    private var trackerSheetBinding: Binding<MediaDetailTrackerSheetIntent?> {
        Binding(
            get: { viewModel.trackerSheetIntent },
            set: { if $0 == nil { viewModel.dismissTrackerSheet() } }
        )
    }

    private var downloadSheetBinding: Binding<DownloadSheet?> {
        Binding(
            get: { viewModel.downloadSheet },
            set: { if $0 == nil { viewModel.dismissDownloadSheet() } }
        )
    }

    /// The download sheet has finished closing. A saved-copy hand-off opens its reader now, never in the same
    /// callback that closed the sheet; the presentation reported is the one the sheet displayed.
    private func downloadSheetDidDismiss() {
        // Reports the end of the dismissal, so a metered prompt held behind this sheet can be shown.
        viewModel.downloadBatch.downloadSheetDidDismiss()
        guard let id = displayedAlternativeID else { return }
        displayedAlternativeID = nil
        viewModel.downloadedAlternativeSheetDidDismiss(presentationID: id)
    }

    /// The one download sheet: the scanlator chooser, then the preview, in the same presentation.
    @ViewBuilder
    private func downloadSheetContent(_ sheet: DownloadSheet) -> some View {
        switch sheet {
        case .moreCount(let prompt):
            DownloadMorePromptView(
                prompt: prompt,
                onContinue: { count in
                    viewModel.downloadBatch.confirmDownloadMore(count: count, promptID: prompt.id)
                },
                onCancel: viewModel.downloadBatch.dismissDownloadSheet
            )
        case .chooser(let presentation):
            EditionChooserSheet(
                presentation: presentation,
                isApplying: viewModel.downloadBatch.isApplyingChoice,
                uploads: EditionUploadsSection(
                    state: viewModel.downloadBatch.enumeration,
                    canFind: viewModel.downloadBatch.canFindAllUploads,
                    isBusy: viewModel.downloadBatch.isApplyingChoice || viewModel.downloadBatch.isEnqueuing,
                    onFind: { _ = viewModel.downloadBatch.findAllUploads(chooserID: presentation.id) },
                    onCancel: viewModel.downloadBatch.cancelEnumeration,
                    onDownload: { _ = viewModel.downloadBatch.downloadEnumeratedUploads(keys: $0, chooserID: presentation.id) }
                ),
                onConfirm: { selection, remember in
                    _ = viewModel.downloadBatch.applyEditionChoice(
                        selection, remember: remember, then: presentation.action, chooserID: presentation.id
                    )
                },
                onCancel: viewModel.downloadBatch.dismissDownloadSheet
            )
        case .preview(let preview):
            DownloadPreviewSheet(
                preview: preview,
                availableBytes: viewModel.downloadBatch.availableBytes,
                isEnqueuing: viewModel.downloadBatch.isEnqueuing,
                onConfirm: { viewModel.downloadBatch.confirmDownloadPreview(including: $0, previewID: preview.id) },
                onCancel: viewModel.downloadBatch.dismissDownloadSheet,
                onEditFallback: { viewModel.downloadBatch.editFallbackOrder(previewID: preview.id) }
            )
        case .downloadedAlternatives(let id):
            downloadedAlternativeContent(id: id)
        }
    }

    /// The saved-copy chooser, only while the model's state is the presentation this sheet was asked for. A
    /// marker without its state belongs to a sheet that is closing and shows nothing.
    @ViewBuilder
    private func downloadedAlternativeContent(id: UUID) -> some View {
        if viewModel.downloadedAlternativeState.context?.id == id {
            DownloadedAlternativeSheet(
                state: viewModel.downloadedAlternativeState,
                onSelect: { viewModel.selectDownloadedAlternative($0, presentationID: $1) },
                onConfirm: { viewModel.confirmDownloadedAlternative(presentationID: $0) },
                onCancel: viewModel.cancelDownloadedAlternatives
            )
            .onAppear { displayedAlternativeID = id }
            .onChange(of: id) { displayedAlternativeID = $0 }
        } else {
            Color.clear
        }
    }

    private var readerDestinationBinding: Binding<MediaDetailReaderDestination?> {
        Binding(
            get: { viewModel.readerDestination },
            set: { if $0 == nil { viewModel.dismissReader() } }
        )
    }

    private var categoryAssignmentBinding: Binding<MediaDetailCategoryAssignmentIntent?> {
        Binding(
            get: { viewModel.categoryAssignmentIntent },
            set: { if $0 == nil { viewModel.dismissCategoryAssignment() } }
        )
    }

    private var relinkPresentationBinding: Binding<MediaDetailRelinkPresentation?> {
        Binding(
            get: { viewModel.relinkPresentation },
            set: { if $0 == nil { viewModel.dismissRelink() } }
        )
    }

    @ViewBuilder
    private var chapterSection: some View {
        switch viewModel.detailLoadState {
        case .idle, .loading:
            ProgressView("Loading...")
                .frame(maxWidth: .infinity)
                .padding(.vertical, 32)
        case .content, .failure, .savedOnly:
            loadedChapterSection
        }
    }

    @ViewBuilder
    private var loadedChapterSection: some View {
        if let message = viewModel.relinkDownloadsNotice {
            relinkDownloadsNotice(message)
        }

        serverActionBanner

        if case .failure(let message, let needsSignIn) = viewModel.detailLoadState {
            detailFailureBanner(message: message, needsSignIn: needsSignIn, notice: viewModel.offlineNotice)
        }

        if let notice = viewModel.offlineNotice, notice.kind == .savedOnly {
            savedOnlyNotice(notice)
        }

        let displayed = viewModel.displayedChapters
        let chapters = viewModel.media.chapterList ?? []
        // Saved editions the list lacks still show, even when the list itself is empty. An empty list still
        // offers to link the series to a source that has chapters.
        if viewModel.offersRelinkBanner {
            relinkBanner
        }
        if !chapters.isEmpty || viewModel.savedOnlyChapterCount > 0 {
            chapterListHeader(
                totalCount: chapters.count + viewModel.savedOnlyChapterCount,
                displayedChapters: displayed
            )
            let textKeys = chapters.textChapterKeysInMixedSeries(defaultKind: viewModel.media is Novel ? .text : .images)
            chapterList(chapters: displayed, textKeys: textKeys)
        } else if !viewModel.offersRelinkBanner,
                  viewModel.detailLoadState == .content || viewModel.detailLoadState == .savedOnly {
            Text("No content found.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 32)
        }
    }

    /// Shown after a relink cancelled queued downloads, until the user dismisses it.
    private func relinkDownloadsNotice(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: viewModel.dismissRelinkDownloadsNotice) {
                Image(systemName: "xmark")
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(String(
                localized: "Dismiss",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "Accessibility label of the button that closes the notice about downloads that were cancelled when a series was linked to another source."
            ))
        }
        .padding(.horizontal, 16)
    }

    /// Shown above a saved series that opens without a source that can refresh it.
    private func savedOnlyNotice(_ notice: MediaDetailOfflineNotice) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(String(
                localized: "Showing saved details. They refresh when the source is available again.",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "Notice above a saved series shown from this device's saved copy because its source is not installed, is incompatible, or failed to load. The details refresh once the source works again."
            ))
            OfflineNoticeUpdatedLine(notice: notice)
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
    }

    private func detailFailureBanner(message: String, needsSignIn: Bool, notice: MediaDetailOfflineNotice?) -> some View {
        VStack(spacing: 12) {
            if let notice, notice.kind == .offline {
                Image(systemName: "wifi.slash")
                    .font(.system(size: 36, weight: .thin))
                    .foregroundStyle(.secondary)
                Text(String(
                    localized: "Offline — showing saved details",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Notice above a saved series whose details could not be refreshed because the device has no network. The details shown are the ones saved on this device."
                ))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                OfflineNoticeUpdatedLine(notice: notice)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            } else {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 36, weight: .thin))
                    .foregroundStyle(.red)
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            Button("Retry") {
                viewModel.retryDetailLoad()
            }
            .buttonStyle(.bordered)
            if needsSignIn, signIn.target(pluginID: viewModel.pluginID) != nil {
                Button("Sign In") {
                    viewModel.showSignIn = true
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
        .padding(.vertical, 32)
    }

    private func chapterListHeader(
        totalCount: Int,
        displayedChapters: [M.Chapter]
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let upNext = viewModel.resumeChapter {
                upNextCard(upNext)
            }

            if let anime = viewModel.media as? Anime,
               let seasons = anime.seasons,
               seasons.count > 1 {
                Picker("Season", selection: $viewModel.selectedGroup) {
                    ForEach(seasons, id: \.key) { season in
                        Text(season.title).tag(season.key as String?)
                    }
                }
                .pickerStyle(.menu)
                .padding(.horizontal, 16)
            }

            chapterControls(
                allChapterCount: totalCount,
                displayedChapterCount: displayedChapters.count
            )
        }
    }

    /// Identifies the unit opened by the hero's primary action.
    private func upNextCard(_ chapter: M.Chapter) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Up next", comment: "Heading of the series page card for the unit that Resume opens.")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(ChapterThreadLayout.numberLabel(for: chapter))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if let title = chapter.title, !title.isEmpty {
                    Text(title)
                        .font(.headline)
                        .lineLimit(2)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.itoCardBackground))
        .padding(.horizontal, 16)
    }

    private var resumeTitle: String {
        if viewModel.isResumeRereading {
            return viewModel.media is Anime ? String(localized: "Watch Again", bundle: AppLocalization.bundle, locale: AppLocalization.locale) : String(localized: "Read Again", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        }
        return viewModel.hasReadProgress ? String(localized: "Resume", bundle: AppLocalization.bundle, locale: AppLocalization.locale) : String(localized: "Start", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
    }

    private var resumeIcon: String {
        if viewModel.isResumeRereading { return "arrow.counterclockwise" }
        if viewModel.media is Anime { return "play.fill" }
        return viewModel.hasReadProgress ? "book.fill" : "play.fill"
    }

    private func chapterControls(
        allChapterCount: Int,
        displayedChapterCount: Int
    ) -> some View {
        let title = viewModel.media is Anime ? String(localized: "Episodes", bundle: AppLocalization.bundle, locale: AppLocalization.locale) : String(localized: "Chapters", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        let isFiltered = viewModel.filterOption != .all || viewModel.sortOrder != .descending
        return VStack(spacing: 12) {
            HStack(alignment: .center) {
                HStack(spacing: 5) {
                    Text(title).font(.title3).fontWeight(.bold)
                    if viewModel.filterOption == .all {
                        Text("· \(allChapterCount)")
                            .font(.title3)
                            .foregroundStyle(.tertiary)
                    } else {
                        Text("· \(displayedChapterCount) of \(allChapterCount)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                if viewModel.showsBatchDownloadControls {
                    DownloadPresetMenu(
                        isEnabled: !viewModel.downloadBatch.isEnqueuing,
                        customPresets: viewModel.downloadBatch.customPresets,
                        onSelect: { viewModel.startDownload($0) },
                        onDownloadMore: { viewModel.presentDownloadMore() },
                        onChooseScanlators: { viewModel.openEditionChooser() }
                    )
                    .padding(.trailing, 8)
                }
                chapterFilterMenu(isFiltered: isFiltered)
            }
            .padding(.horizontal, 16)

            if viewModel.showsAutomaticDownloads {
                AutomaticDownloadsRow(
                    entry: viewModel.automaticRule.entry,
                    row: viewModel.automaticRule.row,
                    action: { viewModel.automaticRule.open() }
                )
            }

            if viewModel.showsDownloadControls, !viewModel.downloadBatch.summary.isEmpty {
                SeriesDownloadSummaryView(
                    summary: viewModel.downloadBatch.summary,
                    byteCount: viewModel.downloadBatch.storedBytes,
                    coversEntireSeries: viewModel.offlineCoverage() == .entireSeries
                )
            }

            if isFiltered {
                activeFilters
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private func chapterFilterMenu(isFiltered: Bool) -> some View {
        Menu {
            Section("Sort Order") {
                ForEach(ChapterSortOrder.allCases, id: \.self) { order in
                    Button {
                        withAnimation { viewModel.sortOrder = order }
                    } label: {
                        Label(
                            order.localizedTitle,
                            systemImage: viewModel.sortOrder == order ? "checkmark" : order.icon
                        )
                    }
                }
            }

            Section("Show") {
                ForEach(ChapterFilterOption.allCases, id: \.self) { option in
                    Button {
                        withAnimation { viewModel.filterOption = option }
                    } label: {
                        Label(
                            option.localizedTitle,
                            systemImage: viewModel.filterOption == option
                                ? "checkmark"
                                : option.icon
                        )
                    }
                }
            }

            if isFiltered {
                Divider()
                Button(role: .destructive) {
                    withAnimation {
                        viewModel.sortOrder = .descending
                        viewModel.filterOption = .all
                    }
                } label: {
                    Label("Reset Filters", systemImage: "arrow.counterclockwise")
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(
                    systemName: isFiltered
                        ? "line.3.horizontal.decrease.circle.fill"
                        : "line.3.horizontal.decrease.circle"
                )
                .font(.system(size: 20))
                if isFiltered {
                    Text("Filtered").font(.caption).fontWeight(.medium)
                }
            }
            .foregroundStyle(isFiltered ? Color.accentColor : Color.secondary)
            .animation(.easeInOut(duration: 0.15), value: isFiltered)
        }
    }

    private var activeFilters: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if viewModel.sortOrder != .descending {
                    ActiveFilterPill(label: viewModel.sortOrder.localizedTitle) {
                        withAnimation { viewModel.sortOrder = .descending }
                    }
                }
                if viewModel.filterOption != .all {
                    ActiveFilterPill(label: viewModel.filterOption.localizedTitle) {
                        withAnimation { viewModel.filterOption = .all }
                    }
                }
            }
            .padding(.horizontal, 16)
        }
    }

    /// `textKeys` comes from the whole series, so a filter that leaves only text chapters keeps their marks.
    private func chapterList(chapters: [M.Chapter], textKeys: Set<String>) -> some View {
        let roles = ChapterThreadLayout.roles(
            for: chapters.map { (key: $0.key, isRead: viewModel.isRead($0)) },
            upNextKey: viewModel.resumeChapter?.key
        )
        let steps = ChapterThreadLayout.steps(for: roles)
        let stepsByKey = Dictionary(zip(chapters.map(\.key), steps), uniquingKeysWith: { first, _ in first })
        let languagesByKey = Dictionary(
            zip(chapters.map(\.key), ChapterUploadLanguage.labels(for: chapters)),
            uniquingKeysWith: { first, _ in first }
        )
        return LazyVStack(spacing: 0) {
            ForEach(chapters, id: \.key) { chapter in
                let thread = stepsByKey[chapter.key]
                ChapterRowView(
                    chapter: chapter,
                    isRead: viewModel.isRead(chapter),
                    marksText: textKeys.contains(chapter.key),
                    downloadState: viewModel.downloadState(for: chapter),
                    isSavedOnly: viewModel.isSavedOnlyRow(chapter),
                    thread: thread,
                    uploadLanguage: languagesByKey[chapter.key] ?? nil,
                    isBookmarked: viewModel.isBookmarked(chapter),
                    menu: viewModel.serverActions.isSelecting ? nil : chapterMenu(for: chapter),
                    selection: viewModel.serverActions.isSelecting ? viewModel.serverActions.selectedKeys.contains(chapter.key) : nil
                ) {
                    if viewModel.serverActions.isSelecting {
                        viewModel.serverActions.toggleSelection(chapter.key)
                    } else {
                        viewModel.selectChapter(chapter)
                    }
                }
                // Threaded rows start their divider past the thread column, so the rule follows the title.
                Divider().padding(.leading, thread == nil ? 16 : 48)
            }
        }
    }

    private var relinkBanner: some View {
        VStack(spacing: 16) {
            Image(systemName: "link.badge.plus")
                .font(.system(size: 36, weight: .thin))
                .foregroundStyle(.orange)
            VStack(spacing: 4) {
                Text("Content Not Found").font(.headline)
                Text("This item may have been imported with an incompatible content key. Search this source to link it to the correct entry.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            Button(action: viewModel.openRelink) {
                Label("Search & Link", systemImage: "magnifyingglass")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .controlSize(.large)
            .padding(.horizontal, 32)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 32)
        .frame(maxWidth: .infinity)
    }

    private var relinkSearchSheet: some View {
        NavigationView {
            Group {
                switch viewModel.relinkSearchState {
                case .idle, .loading:
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("Searching for \"\(viewModel.media.title)\"…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .empty:
                    relinkEmptyState(message: String(localized: "No results found. Try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale))
                case .failure(let message):
                    relinkEmptyState(message: message)
                case .results:
                    relinkResultsList
                }
            }
            .overlay {
                if viewModel.isRelinkMutationInFlight {
                    ZStack {
                        Rectangle().fill(.regularMaterial).ignoresSafeArea()
                        ProgressView("Linking…")
                    }
                }
            }
            .navigationTitle("Link to Source")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: viewModel.dismissRelink)
                        .disabled(viewModel.isRelinkMutationInFlight)
                }
            }
        }
    }

    private func relinkEmptyState(message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 36, weight: .thin))
                .foregroundStyle(.secondary)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Retry", action: viewModel.retryRelinkSearch)
                .buttonStyle(.bordered)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var relinkResultsList: some View {
        List(viewModel.relinkSearchResults, id: \.key) { result in
            Button {
                Task { await viewModel.performRelink(with: result) }
            } label: {
                HStack(spacing: 12) {
                    // The app's image pipeline, so plugin (`ito://`) covers load too.
                    LazyImage(request: coverRequests.request(URL(string: result.cover ?? ""), pluginID: viewModel.pluginID)) { state in
                        if let image = state.image {
                            image.resizable().scaledToFill()
                        } else {
                            Rectangle().fill(.quaternary)
                        }
                    }
                    .processors([.resize(width: 96)])
                    .frame(width: 48, height: 68)
                    .cornerRadius(6)
                    .clipped()

                    VStack(alignment: .leading, spacing: 3) {
                        Text(result.title)
                            .font(.body)
                            .foregroundColor(.primary)
                            .lineLimit(2)
                        if let authors = result.authors, !authors.isEmpty {
                            Text(authors.joined(separator: ", "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Text("Key: \(result.key)")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: "arrow.right.circle")
                        .foregroundStyle(Color.accentColor)
                }
                .padding(.vertical, 4)
            }
            .disabled(viewModel.isRelinkMutationInFlight)
        }
        .listStyle(.insetGrouped)
    }
}

private struct ActiveFilterPill: View {
    let label: String
    let onRemove: () -> Void

    var body: some View {
        Button(action: onRemove) {
            HStack(spacing: 4) {
                Text(label).font(.caption).fontWeight(.medium)
                Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.accentColor.opacity(0.12))
            .foregroundStyle(Color.accentColor)
            .cornerRadius(12)
        }
        .buttonStyle(.plain)
    }
}

/// "Updated 3 hours ago", kept current while the screen stays open.
private struct OfflineNoticeUpdatedLine: View {
    let notice: MediaDetailOfflineNotice

    var body: some View {
        if notice.refreshedAt != nil {
            TimelineView(.periodic(from: .now, by: 60)) { context in
                if let text = notice.updatedText(relativeTo: context.date) {
                    Text(text)
                }
            }
        }
    }
}
