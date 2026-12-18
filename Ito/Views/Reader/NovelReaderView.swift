import SwiftUI
import ito_runner

struct NovelReaderView: View {
    @ObservedObject private var viewModel: NovelReaderViewModel
    let onPresentationReady: (UUID, UUID) -> Void
    let onPresentationFailed: (UUID, UUID) -> Void
    let onInitialImageVisibleLeaseAcquired: (UUID, UUID) -> Void
    let signIn: PluginSignInSheets
    @State private var showUI = true
    @State private var showSettings = false
    @State private var showSignIn = false
    @State private var showsChapterList = false
    /// Screen brightness before the reader's slider first changed it; put back on close.
    @State private var brightnessBeforeReading: CGFloat?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    /// The route owns the reader; this view only draws it and reports what the route asked to be told.
    init(
        viewModel: NovelReaderViewModel,
        onPresentationReady: @escaping (UUID, UUID) -> Void,
        onPresentationFailed: @escaping (UUID, UUID) -> Void,
        onInitialImageVisibleLeaseAcquired: @escaping (UUID, UUID) -> Void,
        signIn: PluginSignInSheets
    ) {
        self.viewModel = viewModel
        self.onPresentationReady = onPresentationReady
        self.onPresentationFailed = onPresentationFailed
        self.onInitialImageVisibleLeaseAcquired = onInitialImageVisibleLeaseAcquired
        self.signIn = signIn
    }

    var body: some View {
        GeometryReader { geometry in
            readerBody(
                safeAreaBottom: geometry.safeAreaInsets.bottom > 0
                    ? geometry.safeAreaInsets.bottom
                    : 34,
                size: geometry.size,
                widthClass: WidthClass.make(
                    size: geometry.size,
                    verticallyRegular: verticalSizeClass == .regular
                )
            )
        }
        .navigationBarHidden(true)
        .statusBarHidden(!showUI)
        .task { viewModel.start() }
        .onAppear { viewModel.appear() }
        .onDisappear {
            viewModel.disappear()
            if let brightnessBeforeReading {
                UIScreen.main.brightness = brightnessBeforeReading
                self.brightnessBeforeReading = nil
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase != .active { viewModel.cancelGroupSwitch() }
        }
        .onChange(of: showUI) { visible in
            if !visible { showsChapterList = false }
        }
        .onChange(of: showsChapterList) { isShowing in
            if isShowing { closeSettings() }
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
        .sheet(isPresented: $showSignIn, onDismiss: {
            // A failed chapter load retries that load; a failed next-chapter load retries the append.
            if case .failure = viewModel.loadPhase { viewModel.retry() } else { viewModel.retryNextChapter() }
        }) {
            if let target = signIn.target(pluginID: viewModel.pluginID) {
                signIn.sheet(for: target)
            }
        }
    }

    private func readerBody(
        safeAreaBottom: CGFloat,
        size: CGSize,
        widthClass: WidthClass
    ) -> some View {
        ZStack {
            viewModel.theme.backgroundColor.edgesIgnoringSafeArea(.all)

            switch viewModel.loadPhase {
            // These sit on the reading theme's background, so they use its text colour too.
            case .idle, .loading:
                ProgressView("Loading Chapter...")
                    .tint(viewModel.theme.textColor)
                    .foregroundColor(viewModel.theme.textColor)
            case .failure(let error, let needsSignIn):
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.largeTitle)
                        .foregroundColor(viewModel.theme.textColor.opacity(0.7))
                    Text("Couldn't load this chapter")
                        .font(.headline)
                        .foregroundColor(viewModel.theme.textColor)
                    Text(error)
                        .font(.footnote)
                        .foregroundColor(viewModel.theme.textColor.opacity(0.6))
                        .multilineTextAlignment(.center)
                    Button("Try Again") { viewModel.retry() }
                        .buttonStyle(.bordered)
                        .tint(viewModel.theme.textColor)
                        .padding(.top, 4)
                    if needsSignIn, signIn.target(pluginID: viewModel.pluginID) != nil {
                        Button("Sign In") { showSignIn = true }
                            .buttonStyle(.bordered)
                            .tint(viewModel.theme.textColor)
                    }
                    if viewModel.canReadDownloadedCopy {
                        Button {
                            viewModel.readDownloadedCopy()
                        } label: {
                            Text("Read Downloaded Copy",
                                 comment: "Reader error: reopen this chapter from its saved copy after reading it online failed")
                        }
                            .buttonStyle(.bordered)
                            .tint(viewModel.theme.textColor)
                    }
                }
                .padding(32)
            case .content:
                readerContent(safeAreaBottom: safeAreaBottom)
            }

            if showUI {
                VStack {
                    ReaderHeaderView(
                        title: viewModel.entry.title,
                        chapterTitle: ReaderChapterTitle.heading(
                            title: viewModel.currentChapter.title,
                            number: viewModel.currentChapter.chapterNumber
                        ),
                        canShowChapters: viewModel.canShowChapterList,
                        isShowingChapters: $showsChapterList,
                        presentsAsPopover: widthClass == .regular,
                        chapterList: chapterList(.popover),
                        onDismiss: { dismiss() }
                    )

                    Spacer()

                    NovelReaderFooterView(
                        hasPrev: viewModel.boundaryBefore(viewModel.currentChapter).canNavigate,
                        hasNext: viewModel.boundaryAfter(viewModel.currentChapter).canNavigate,
                        safeAreaBottom: safeAreaBottom,
                        onPrevChapter: { viewModel.goToPreviousChapter() },
                        onNextChapter: { viewModel.goToNextChapter() },
                        onSettings: {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                                showSettings = true
                            }
                        }
                    )
                }
                .transition(.opacity)
                .ignoresSafeArea(edges: .bottom)
                .padding(.trailing, showsChapterList && widthClass == .wide ? ReaderChapterListView.panelWidth(for: size) : 0)
            }

            if showsChapterList && widthClass == .wide {
                chapterPanel(width: ReaderChapterListView.panelWidth(for: size))
                    .transition(.move(edge: .trailing))
            }

            if showSettings {
                settingsOverlay(safeAreaBottom: safeAreaBottom)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: showsChapterList)
        .onChange(of: widthClass) { _ in showsChapterList = false }
        .sheet(isPresented: Binding(
            get: { showsChapterList && widthClass == .compact },
            set: { showsChapterList = $0 }
        )) {
            chapterList(.sheet).modifier(PresentationDetentsModifier())
        }
    }

    private func chapterList(_ style: ReaderChapterListView.Style) -> ReaderChapterListView {
        ReaderChapterListView(
            rows: viewModel.chapterListRows,
            readerFormat: .text,
            style: style,
            onSelect: { viewModel.jump(to: $0) },
            onClose: { showsChapterList = false }
        )
    }

    private func chapterPanel(width: CGFloat) -> some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            chapterList(.panel)
                .frame(width: width)
                .environment(\.colorScheme, .dark)
        }
    }

    @ViewBuilder
    private func readerContent(safeAreaBottom: CGFloat) -> some View {
        if viewModel.isPaging {
            NovelPagingReaderView(
                imageSession: viewModel.imageSession,
                loadedChapters: viewModel.loadedChapters,
                fontSize: viewModel.fontSize,
                fontFamily: viewModel.fontFamily,
                lineSpacing: viewModel.lineSpacing,
                theme: viewModel.theme,
                prefetchChapters: viewModel.prefetchChapters,
                // The paged view only calls this when Seamless Reading prefetches the next chapter.
                onLoadNextChapter: { viewModel.loadNextChapter(trigger: .seamless) },
                appendFailed: viewModel.appendFailed,
                onRetryNextChapter: { viewModel.retryNextChapter() },
                boundaryNotice: viewModel.loadedChapters.last.flatMap {
                    ReaderBoundaryNotice.text(for: viewModel.boundaryAfter($0.chapter), isNext: true)
                },
                currentChapter: Binding(
                    get: { viewModel.currentChapter },
                    set: { viewModel.pagedChapterChanged($0) }
                ),
                restoreAnchor: viewModel.restoreAnchor,
                onRestoreAnchorApplied: { viewModel.consumeRestoreAnchor($0) },
                onPositionChanged: { chapterID, offset, isLast in
                    // A layout finishing after a switch to scrolling must not move the place.
                    guard viewModel.isPaging else { return }
                    viewModel.readingPositionChanged(
                        chapterID: chapterID,
                        offset: offset,
                        reachedEnd: isLast
                    )
                },
                // Before the first chapter only a neighbor that opens in the other reader is offered; where
                // the previous chapter is locked, not downloaded or from another group, reading stays as it was.
                previousBoundaryNotice: viewModel.loadedChapters.first.flatMap {
                    let boundary = viewModel.boundaryBefore($0.chapter)
                    return boundary.isHandoff ? ReaderBoundaryNotice.text(for: boundary, isNext: false) : nil
                },
                onBoundaryNoticeTap: { requestPagedNoticeAction(isNext: true) },
                onPreviousBoundaryNoticeTap: { requestPagedNoticeAction(isNext: false) },
                onInitialLayoutApplied: { _, chapterID in
                    guard case .staged(let requestID, let visitID) = viewModel.presentationMode,
                          chapterID == viewModel.loadedChapters.first?.id else { return }
                    onPresentationReady(requestID, visitID)
                },
                onLayoutFailed: {
                    guard case .staged(let requestID, let visitID) = viewModel.presentationMode else { return }
                    onPresentationFailed(requestID, visitID)
                },
                onInitialImageVisibleLease: { key in reportInitialImage(key) }
            )
            .simultaneousGesture(toggleUIGesture)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    // Paragraphs are a line apart, like the blank line between them in paged mode.
                    LazyVStack(alignment: .leading, spacing: CGFloat(viewModel.fontSize)) {
                        ForEach(viewModel.loadedChapters) { loadedChapter in
                            Text(ReaderChapterTitle.heading(title: loadedChapter.chapter.title, number: loadedChapter.chapter.chapterNumber))
                                .font(
                                    viewModel.fontFamily.swiftUIFont(
                                        size: CGFloat(viewModel.fontSize) + 6,
                                        weight: .bold
                                    )
                                )
                                .foregroundColor(viewModel.theme.textColor)
                                .padding(.vertical)
                                .padding(.horizontal)
                                .onAppear {
                                    viewModel.continuousChapterTitleAppeared(loadedChapter)
                                    reportContinuousLayoutIfReady()
                                }
                                .onDisappear {
                                    viewModel.continuousChapterTitleDisappeared(loadedChapter)
                                }

                            ForEach(Array(loadedChapter.pages.enumerated()), id: \.offset) { index, page in
                                pageText(for: page, pageID: blockID(loadedChapter.id, index))
                                    .id(blockID(loadedChapter.id, index))
                                    .onAppear {
                                        viewModel.continuousPageAppeared(
                                            chapterID: loadedChapter.id,
                                            pageIndex: index
                                        )
                                        reportContinuousLayoutIfReady()
                                    }
                                    .onDisappear {
                                        viewModel.continuousPageDisappeared(
                                            chapterID: loadedChapter.id,
                                            pageIndex: index
                                        )
                                    }
                            }

                            // Only scrolls into view at the end of the chapter's text.
                            Color.clear
                                .frame(height: 1)
                                .onAppear {
                                    viewModel.continuousChapterEndAppeared(chapterID: loadedChapter.id)
                                }
                                .onDisappear {
                                    viewModel.continuousChapterEndDisappeared(chapterID: loadedChapter.id)
                                }
                        }
                        // On the text only, so tapping the end row's buttons leaves the controls.
                        .simultaneousGesture(toggleUIGesture)

                        endOfListRow

                        Color.clear.frame(height: safeAreaBottom + 80)
                    }
                    // Wide windows keep the text to a readable line length, centered; narrow windows are unchanged.
                    .frame(
                        maxWidth: NovelReaderLayout.readableTextWidth(fontSize: viewModel.fontSize)
                            + 2 * NovelReaderLayout.pageInset
                    )
                    .frame(maxWidth: .infinity)
                }
                .onAppear { applyRestoreAnchor(with: proxy) }
                .onChange(of: viewModel.restoreAnchor) { _ in applyRestoreAnchor(with: proxy) }
            }
        }
    }

    /// After the last loaded chapter: loading, a failed load to retry, or (with Seamless
    /// Reading off) a button that adds the next chapter below.
    @ViewBuilder
    private var endOfListRow: some View {
        if viewModel.isLoadingNext {
            ProgressView()
                .tint(viewModel.theme.textColor)
                .frame(maxWidth: .infinity)
                .padding()
        } else if let last = viewModel.loadedChapters.last {
            let boundary = viewModel.boundaryAfter(last.chapter)
            if let notice = ReaderBoundaryNotice.text(for: boundary, isNext: true) {
                VStack(spacing: 8) {
                    Image(systemName: notice.systemImage)
                        .font(.title2)
                        .accessibilityHidden(true)
                    Text(notice.text)
                        .font(.subheadline)
                    if let candidate = boundary.candidate {
                        Text(ReaderChapterTitle.heading(title: candidate.title, number: candidate.chapterNumber))
                            .font(.footnote)
                            .opacity(0.7)
                    }
                }
                .multilineTextAlignment(.center)
                .foregroundColor(viewModel.theme.textColor)
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .onTapGesture {
                    if notice.requestsHandoff {
                        viewModel.requestHandoff(direction: .next, position: .start, trigger: .chapterControl, atLoadedEdge: true)
                    } else if notice.requestsGroupConsent {
                        viewModel.requestGroupSwitch(.next, atLoadedEdge: true)
                    }
                }
                .onAppear { viewModel.continuousHandoffBoundaryAppeared() }
                .onDisappear { viewModel.releaseHandoffLatch() }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(notice.requestsGroupConsent || notice.requestsHandoff ? .isButton : [])
                .padding()
            } else if let next = boundary.chapter {
                if viewModel.appendFailed {
                    VStack(spacing: 8) {
                        Text("Couldn't load the next chapter")
                            .font(.subheadline)
                            .foregroundColor(viewModel.theme.textColor)
                        Button("Try Again") { viewModel.retryNextChapter() }
                        if viewModel.appendNeedsSignIn, signIn.target(pluginID: viewModel.pluginID) != nil {
                            Button("Sign In") { showSignIn = true }
                                .buttonStyle(.bordered)
                                .tint(viewModel.theme.textColor)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding()
                } else if viewModel.showsManualNextChapter {
                    Button(action: { viewModel.loadNextChapter(trigger: .reader) }) {
                        VStack(spacing: 4) {
                            Text("Next Chapter")
                                .font(.caption.weight(.semibold))
                                .textCase(.uppercase)
                            Text(ReaderChapterTitle.heading(title: next.title, number: next.chapterNumber))
                                .font(.headline)
                                .multilineTextAlignment(.center)
                        }
                        .foregroundColor(viewModel.theme.textColor)
                        .frame(maxWidth: .infinity)
                        .padding()
                    }
                }
            }
        }
    }

    private func blockID(_ chapterID: UUID, _ index: Int) -> String {
        "\(chapterID.uuidString)#\(index)"
    }

    private func applyRestoreAnchor(with proxy: ScrollViewProxy) {
        guard let anchor = viewModel.restoreAnchor,
              let loaded = viewModel.loadedChapters.first(where: { $0.id == anchor.chapterID })
        else { return }
        let block = NovelTextOffsets.blockIndex(containing: anchor.offset, in: loaded.pages)
        proxy.scrollTo(blockID(anchor.chapterID, block), anchor: .top)
        viewModel.consumeRestoreAnchor(anchor)
        // The place is applied: that is the evidence a destination behind the visible reader is laid out,
        // including a short chapter whose rows were already on screen and will not appear again.
        reportContinuousLayoutIfReady()
    }

    private var toggleUIGesture: some Gesture {
        TapGesture().onEnded {
            withAnimation(.easeInOut(duration: 0.2)) {
                showUI.toggle()
            }
        }
    }

    private func settingsOverlay(safeAreaBottom: CGFloat) -> some View {
        ZStack {
            Color.black.opacity(0.4)
                .edgesIgnoringSafeArea(.all)
                .onTapGesture(perform: closeSettings)
                .accessibilityLabel("Close Settings")
                .accessibilityAddTraits(.isButton)
                .transition(.opacity)
                .zIndex(10)

            VStack(spacing: 0) {
                Spacer()

                NovelReaderSettingsView(
                    fontSize: Binding(
                        get: { viewModel.fontSize },
                        set: { viewModel.setFontSize($0) }
                    ),
                    lineSpacing: Binding(
                        get: { viewModel.lineSpacing },
                        set: { viewModel.setLineSpacing($0) }
                    ),
                    fontFamily: Binding(
                        get: { viewModel.fontFamily },
                        set: { viewModel.setFontFamily($0) }
                    ),
                    theme: Binding(
                        get: { viewModel.theme },
                        set: { viewModel.setTheme($0) }
                    ),
                    isPaging: Binding(
                        get: { viewModel.isPaging },
                        set: { viewModel.setIsPaging($0) }
                    ),
                    prefetchChapters: Binding(
                        get: { viewModel.prefetchChapters },
                        set: { viewModel.setPrefetchChapters($0) }
                    ),
                    askBeforeSwitchingGroups: Binding(
                        get: { viewModel.askBeforeSwitchingGroups },
                        set: { viewModel.setAskBeforeSwitchingGroups($0) }
                    ),
                    onBrightnessChange: { value in
                        if brightnessBeforeReading == nil {
                            brightnessBeforeReading = UIScreen.main.brightness
                        }
                        UIScreen.main.brightness = value
                    }
                )
                // No fixed height: the panel grows with larger text sizes.
                .padding(.bottom, safeAreaBottom)
                .background(Color(UIColor.systemBackground))
                .cornerRadius(24)
                .environment(\.colorScheme, .dark)
            }
            .edgesIgnoringSafeArea(.bottom)
            .transition(.move(edge: .bottom))
            .zIndex(11)
        }
        .accessibilityAction(.escape, closeSettings)
    }

    /// The user tapped the notice at a loaded chapter's edge: continue in the other reader, or ask about the group.
    private func requestPagedNoticeAction(isNext: Bool) {
        let boundary = isNext
            ? viewModel.boundaryAfter(viewModel.loadedChapters.last?.chapter ?? viewModel.currentChapter)
            : viewModel.boundaryBefore(viewModel.currentChapter)
        if boundary.isHandoff {
            viewModel.requestHandoff(
                direction: isNext ? .next : .previous,
                position: isNext ? .start : .end,
                trigger: .chapterControl,
                atLoadedEdge: isNext
            )
        } else if isNext {
            viewModel.requestGroupSwitch(.next, atLoadedEdge: true)
        }
    }

    private func closeSettings() {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
            showSettings = false
        }
    }

    /// A destination built behind the visible reader reports its first image holding a lease of this renderer,
    /// which is when the route's own lease can go.
    private func reportInitialImage(_ key: ReaderPageImageKey) {
        guard let requestID = viewModel.arrivalRequestID, key == viewModel.preparedImageKey else { return }
        onInitialImageVisibleLeaseAcquired(requestID, viewModel.routeVisitID)
    }

    /// The scrolling text is laid out once any pending place is applied and a row of it is on screen.
    private func reportContinuousLayoutIfReady() {
        guard case .staged(let requestID, let visitID) = viewModel.presentationMode,
              !viewModel.isPaging, viewModel.restoreAnchor == nil, !viewModel.loadedChapters.isEmpty else { return }
        onPresentationReady(requestID, visitID)
    }

    @ViewBuilder
    private func pageText(for page: Page, pageID: String) -> some View {
        switch page.content {
        case .text(let text):
            SelectableTextView(
                text: text,
                font: viewModel.fontFamily.uiFont(size: CGFloat(viewModel.fontSize)),
                textColor: UIColor(viewModel.theme.textColor),
                lineSpacing: CGFloat(viewModel.lineSpacing)
            )
            .padding(.horizontal)
            .padding(.vertical, 4)
        case .url(let urlString):
            MangaImage(
                urlStr: urlString,
                headers: page.headers,
                session: viewModel.imageSession,
                pageID: pageID,
                foreground: viewModel.theme.textColor,
                interaction: .passive,
                onVisibleLeaseAcquired: { key in
                    reportInitialImage(key)
                    reportContinuousLayoutIfReady()
                }
            )
                .padding(.horizontal)
        }
    }
}

// MARK: - Novel Reader HUD Components

private struct NovelReaderFooterView: View {
    let hasPrev: Bool
    let hasNext: Bool
    let safeAreaBottom: CGFloat

    let onPrevChapter: () -> Void
    let onNextChapter: () -> Void
    let onSettings: () -> Void

    var body: some View {
        HStack {
            if hasPrev {
                Button(action: onPrevChapter) {
                    Image(systemName: "backward.end.fill")
                        .font(.body.weight(.semibold))
                        .foregroundColor(.white)
                }
                .accessibilityLabel("Previous Chapter")
            } else {
                Color.clear.frame(width: 16, height: 16).accessibilityHidden(true)
            }

            Spacer()

            Button(action: onSettings) {
                Image(systemName: "gearshape.fill")
                    .font(.title3.weight(.semibold))
                    .foregroundColor(.white)
            }
            .accessibilityLabel("Reader Settings")

            Spacer()

            if hasNext {
                Button(action: onNextChapter) {
                    Image(systemName: "forward.end.fill")
                        .font(.body.weight(.semibold))
                        .foregroundColor(.white)
                }
                .accessibilityLabel("Next Chapter")
            } else {
                Color.clear.frame(width: 16, height: 16).accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
        .background(.ultraThinMaterial, in: Capsule())
        .environment(\.colorScheme, .dark)
        .padding(.horizontal, 20)
        .padding(.bottom, safeAreaBottom)
    }
}

// MARK: - Novel Reader Settings Models & View

enum NovelTheme: String, CaseIterable, Identifiable {
    case system = "System"
    case white = "White"
    case cream = "Cream"
    case mint = "Mint"
    case sepia = "Sepia"
    case dark = "Dark"
    var id: String { rawValue }

    var localizedTitle: String {
        switch self {
        case .system: return String(localized: "System", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Reader background theme: follows the system appearance")
        case .white: return String(localized: "White", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Reader background theme")
        case .cream: return String(localized: "Cream", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Reader background theme")
        case .mint: return String(localized: "Mint", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Reader background theme")
        case .sepia: return String(localized: "Sepia", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Reader background theme")
        case .dark: return String(localized: "Dark", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Reader background theme")
        }
    }

    var backgroundColor: Color {
        switch self {
        case .system: return Color(UIColor.systemBackground)
        case .white: return Color.white
        case .cream: return Color(red: 0.96, green: 0.93, blue: 0.86)
        case .mint: return Color(red: 0.88, green: 0.93, blue: 0.93)
        case .sepia: return Color(red: 0.85, green: 0.77, blue: 0.68)
        case .dark: return Color(white: 0.1)
        }
    }

    var textColor: Color {
        switch self {
        case .system: return Color.primary
        case .white: return Color.black
        case .cream: return Color(red: 0.2, green: 0.2, blue: 0.2)
        case .mint: return Color(red: 0.15, green: 0.2, blue: 0.25)
        case .sepia: return Color(red: 0.27, green: 0.20, blue: 0.13)
        case .dark: return Color(white: 0.85)
        }
    }
}

enum SettingsTab {
    case typography
    case theme
    case reading
}

enum NovelFont: String, CaseIterable, Identifiable {
    case system = "System"
    case serif = "Serif"
    case monospaced = "Monospace"
    case rounded = "Rounded"
    case lora = "Lora"
    case karla = "Karla"
    case rubik = "Rubik"
    case cardo = "Cardo"
    case nunito = "Nunito"
    case merriweather = "Merriweather"

    var id: String { rawValue }

    var localizedTitle: String {
        switch self {
        case .system: return String(localized: "System", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Reading font: the system font")
        case .serif: return String(localized: "Serif", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Reading font: generic serif face")
        case .monospaced: return String(localized: "Monospace", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Reading font: generic monospaced face")
        case .rounded: return String(localized: "Rounded", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Reading font: the system rounded face")
        case .lora, .karla, .rubik, .cardo, .nunito, .merriweather: return rawValue
        }
    }

    func swiftUIFont(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        switch self {
        case .system: return .system(size: size, weight: weight, design: .default)
        case .serif: return .system(size: size, weight: weight, design: .serif)
        case .monospaced: return .system(size: size, weight: weight, design: .monospaced)
        case .rounded: return .system(size: size, weight: weight, design: .rounded)
        case .lora: return .custom(weight == .bold ? "Lora-Bold" : "Lora-Regular", size: size)
        case .karla: return .custom(weight == .bold ? "Karla-Bold" : "Karla-Regular", size: size)
        case .rubik: return .custom(weight == .bold ? "Rubik-Bold" : "Rubik-Regular", size: size)
        case .cardo: return .custom(weight == .bold ? "Cardo-Bold" : "Cardo-Regular", size: size)
        case .nunito: return .custom(weight == .bold ? "Nunito-Bold" : "Nunito-Regular", size: size)
        case .merriweather: return .custom(weight == .bold ? "Merriweather36pt-Bold" : "Merriweather36pt-Regular", size: size)
        }
    }

    nonisolated func uiFont(size: CGFloat, isBold: Bool = false) -> UIFont {
        let fallback = isBold ? UIFont.boldSystemFont(ofSize: size) : UIFont.systemFont(ofSize: size)
        switch self {
        case .system, .rounded: return fallback
        case .serif: return UIFont(name: isBold ? "TimesNewRomanPS-BoldMT" : "TimesNewRomanPSMT", size: size) ?? fallback
        case .monospaced: return UIFont(name: isBold ? "Menlo-Bold" : "Menlo", size: size) ?? fallback
        case .lora: return UIFont(name: isBold ? "Lora-Bold" : "Lora-Regular", size: size) ?? fallback
        case .karla: return UIFont(name: isBold ? "Karla-Bold" : "Karla-Regular", size: size) ?? fallback
        case .rubik: return UIFont(name: isBold ? "Rubik-Bold" : "Rubik-Regular", size: size) ?? fallback
        case .cardo: return UIFont(name: isBold ? "Cardo-Bold" : "Cardo-Regular", size: size) ?? fallback
        case .nunito: return UIFont(name: isBold ? "Nunito-Bold" : "Nunito-Regular", size: size) ?? fallback
        case .merriweather: return UIFont(name: isBold ? "Merriweather36pt-Bold" : "Merriweather36pt-Regular", size: size) ?? fallback
        }
    }
}

struct SelectableTextView: UIViewRepresentable {
    let text: String
    let font: UIFont
    let textColor: UIColor
    /// Space between lines, as in paged mode.
    let lineSpacing: CGFloat

    struct Style: Equatable {
        let text: String
        let font: UIFont
        let textColor: UIColor
        let lineSpacing: CGFloat
    }

    class SelfSizingTextView: UITextView {
        var appliedStyle: Style?
        private var measuredWidth: CGFloat = 0

        override var intrinsicContentSize: CGSize {
            let size = sizeThatFits(CGSize(width: bounds.width > 0 ? bounds.width : UIScreen.main.bounds.width, height: .greatestFiniteMagnitude))
            return size
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            // Height follows width: measure again only when the width actually changed.
            if bounds.width != measuredWidth {
                measuredWidth = bounds.width
                invalidateIntrinsicContentSize()
            }
        }
    }

    func makeUIView(context: Context) -> SelfSizingTextView {
        let textView = SelfSizingTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.isScrollEnabled = false
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        // Disable UITextView's built-in double tap to remove selection conflicts,
        // users can still long-press to select text.
        for recognizer in textView.gestureRecognizers ?? [] {
            if let tapRecognizer = recognizer as? UITapGestureRecognizer, tapRecognizer.numberOfTapsRequired == 2 {
                tapRecognizer.isEnabled = false
            }
        }

        return textView
    }

    func updateUIView(_ uiView: SelfSizingTextView, context: Context) {
        let style = Style(text: text, font: font, textColor: textColor, lineSpacing: lineSpacing)
        guard uiView.appliedStyle != style else { return }
        // Colour alone does not change the text's height.
        let sizeChanged = uiView.appliedStyle.map {
            $0.text != text || $0.font != font || $0.lineSpacing != lineSpacing
        } ?? true
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        uiView.attributedText = NSAttributedString(
            string: text,
            attributes: [.font: font, .foregroundColor: textColor, .paragraphStyle: paragraph]
        )
        uiView.appliedStyle = style
        if sizeChanged {
            uiView.invalidateIntrinsicContentSize()
        }
    }
}

struct NovelReaderSettingsView: View {
    @Binding var fontSize: Double
    @Binding var lineSpacing: Double
    @Binding var fontFamily: NovelFont
    @Binding var theme: NovelTheme
    @Binding var isPaging: Bool
    @Binding var prefetchChapters: Bool
    @Binding var askBeforeSwitchingGroups: Bool
    /// Sets the screen brightness; the reader puts the old value back when it closes.
    let onBrightnessChange: (CGFloat) -> Void

    @State private var activeTab: SettingsTab = .typography
    @State private var brightness: CGFloat = UIScreen.main.brightness

    var body: some View {
        VStack(spacing: 20) {
            // Drag Handle
            Capsule()
                .fill(Color(UIColor.tertiaryLabel))
                .frame(width: 40, height: 5)
                .padding(.top, 12)

            // Core Controls
            VStack {
                if activeTab == .typography {
                    typographyTab
                } else if activeTab == .theme {
                    themeTab
                } else {
                    readingTab
                }
            }
            // A minimum, not a fixed height, so larger text sizes are not cut off.
            .frame(minHeight: 170, alignment: .top)

            // Bottom Toolbar (Footer)
            HStack {
                Spacer()

                tabButton(.typography, systemName: "textformat", label: String(localized: "Text", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Reader settings tab: font size and family"))

                Spacer()

                tabButton(.theme, systemName: "sun.max.fill", label: String(localized: "Appearance", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Reader settings tab: colors and brightness"))

                Spacer()

                tabButton(.reading, systemName: "book.fill", label: String(localized: "Reading", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Reader settings tab: reading options"))

                Spacer()
            }
            .padding(.bottom, 24)
        }
        .background(Color(UIColor.systemBackground))
    }

    private func tabButton(_ tab: SettingsTab, systemName: String, label: String) -> some View {
        Button(action: { activeTab = tab }) {
            Image(systemName: systemName)
                .font(.title2)
                .frame(width: 60, height: 44)
                .foregroundColor(activeTab == tab ? .primary : Color(UIColor.tertiaryLabel))
        }
        .accessibilityLabel(label)
        .accessibilityAddTraits(activeTab == tab ? .isSelected : [])
    }

    private var typographyTab: some View {
        HStack(spacing: 16) {
            // Left Column: Font Size Stepper
            VStack(spacing: 0) {
                Button(action: { fontSize += 2 }) {
                    Text("A⁺")
                        .font(.title2.weight(.bold))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(UIColor.secondarySystemBackground))
                }
                .accessibilityLabel("Larger Text")

                Divider()

                Button(action: { if fontSize > 10 { fontSize -= 2 } }) {
                    Text("A⁻")
                        .font(.title2.weight(.bold))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(UIColor.tertiarySystemBackground))
                }
                .accessibilityLabel("Smaller Text")
            }
            .foregroundColor(.primary)
            .frame(width: 70, height: 140)
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))

            // Right Column
            VStack(spacing: 16) {
                // Top Row: Font Family Selector
                Menu {
                    ForEach(NovelFont.allCases) { f in
                        Button(f.localizedTitle) { fontFamily = f }
                    }
                } label: {
                    HStack {
                        Image(systemName: "textformat")
                            .font(.title3)
                            .foregroundColor(.primary)

                        VStack(alignment: .leading, spacing: 2) {
                            Text("Reading fonts")
                                .font(.subheadline.weight(.medium))
                                .foregroundColor(.primary)
                            Text(fontFamily.localizedTitle)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        Spacer()

                        Image(systemName: "chevron.right")
                            .foregroundColor(.secondary)
                    }
                    .padding()
                    .frame(minHeight: 62)
                    .background(Color(UIColor.secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }

                // Bottom Row: Navigation Mode Toggle
                HStack(spacing: 4) {
                    Button(action: { isPaging = false }) {
                        VStack(spacing: 4) {
                            Image(systemName: "arrow.up.and.down")
                            Text("Scrolling")
                                .font(.caption.weight(.medium))
                        }
                        .frame(maxWidth: .infinity, minHeight: 54)
                        .background(!isPaging ? Color(UIColor.secondarySystemBackground) : Color.clear)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .foregroundColor(!isPaging ? .primary : .secondary)
                    }
                    .accessibilityAddTraits(!isPaging ? .isSelected : [])

                    Button(action: { isPaging = true }) {
                        VStack(spacing: 4) {
                            Image(systemName: "arrow.left.and.right")
                            Text("Paging")
                                .font(.caption.weight(.medium))
                        }
                        .frame(maxWidth: .infinity, minHeight: 54)
                        .background(isPaging ? Color(UIColor.secondarySystemBackground) : Color.clear)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .foregroundColor(isPaging ? .primary : .secondary)
                    }
                    .accessibilityAddTraits(isPaging ? .isSelected : [])
                }
                .padding(4)
                .frame(minHeight: 62)
                .background(Color(UIColor.systemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(Color(UIColor.secondarySystemBackground), lineWidth: 2)
                )
            }
        }
        .padding(.horizontal)
    }

    private var themeTab: some View {
        VStack(spacing: 20) {
            // Theme Color Selector
            HStack(spacing: 0) {
                ForEach(NovelTheme.allCases) { t in
                    Spacer()
                    Button(action: { theme = t }) {
                        ZStack {
                            if t == .system {
                                ZStack {
                                    Circle().fill(Color.white).frame(width: 44, height: 44)
                                    Circle().fill(Color.black).mask(HStack(spacing: 0) { Spacer(); Rectangle() })
                                }
                                .overlay(Circle().stroke(Color.gray.opacity(0.3), lineWidth: 1))
                            } else {
                                Circle()
                                    .fill(t.backgroundColor)
                                    .frame(width: 44, height: 44)
                            }

                            if t == .dark {
                                Image(systemName: "moon.stars.fill")
                                    .foregroundColor(.gray)
                            }

                            if theme == t {
                                Circle()
                                    .stroke(Color.primary, lineWidth: 2)
                                    .frame(width: 50, height: 50)

                                Image(systemName: "checkmark")
                                    .font(.system(size: 16, weight: .bold))
                                    .foregroundColor((t == .dark || t == .system) ? .gray : .black)
                            }
                        }
                        .frame(width: 50, height: 50)
                    }
                    .accessibilityLabel("\(t.localizedTitle) theme")
                    .accessibilityAddTraits(theme == t ? .isSelected : [])
                    Spacer()
                }
            }
            .padding(.vertical, 16)
            .background(Color(UIColor.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))

            // Custom Brightness Slider
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color(UIColor.secondarySystemBackground))
                        .frame(height: 60)

                    Capsule()
                        .fill(Color(UIColor.systemGray3))
                        .frame(width: max(60, geo.size.width * brightness), height: 60)

                    HStack {
                        Image(systemName: "sun.min.fill")
                            .font(.title3)
                            .foregroundColor(Color(UIColor.tertiaryLabel))

                        Spacer()

                        Image(systemName: "sun.max.fill")
                            .font(.title3)
                            .foregroundColor(.primary)
                    }
                    .padding(.horizontal, 20)
                }
                .contentShape(Capsule())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let percent = value.location.x / geo.size.width
                            let newBrightness = max(0, min(1, percent))

                            if abs(brightness - newBrightness) > 0.01 {
                                brightness = newBrightness
                                onBrightnessChange(newBrightness)
                            }
                        }
                )
            }
            .frame(height: 60)
            // VoiceOver: one adjustable control, swiped up or down in steps of 10%.
            .accessibilityElement()
            .accessibilityLabel("Brightness")
            .accessibilityValue("\(Int((brightness * 100).rounded())) percent")
            .accessibilityAdjustableAction { direction in
                let step: CGFloat
                switch direction {
                case .increment: step = 0.1
                case .decrement: step = -0.1
                @unknown default: return
                }
                brightness = max(0, min(1, brightness + step))
                onBrightnessChange(brightness)
            }
            .onAppear {
                brightness = UIScreen.main.brightness
            }
        }
        .padding(.horizontal)
    }

    private var readingTab: some View {
        VStack(spacing: 12) {
            Toggle(isOn: $prefetchChapters) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Seamless Reading")
                        .font(.headline)
                        .foregroundColor(.primary)
                    Text("Automatically fetch and append the next chapter as you approach the end of the current one.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .tint(Color.primary)
            .padding()
            .background(Color(UIColor.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

            Toggle(isOn: $askBeforeSwitchingGroups) {
                Text("Ask before switching groups",
                     comment: "Reader setting, off by default: require confirmation before Next, Previous or Resume opens another translation group's upload")
            }
            .padding()
            HStack {
                Text("Line Spacing")
                    .font(.headline)
                    .foregroundColor(.primary)

                Spacer()

                Button(action: { lineSpacing -= 2 }) {
                    Image(systemName: "minus")
                        .frame(width: 36, height: 36)
                }
                .disabled(lineSpacing <= NovelReaderViewModel.lineSpacingRange.lowerBound)
                .accessibilityLabel("Less Line Spacing")

                Text("\(Int(lineSpacing))")
                    .font(.body.monospacedDigit())
                    .frame(minWidth: 28)
                    .accessibilityLabel("Line spacing \(Int(lineSpacing))")

                Button(action: { lineSpacing += 2 }) {
                    Image(systemName: "plus")
                        .frame(width: 36, height: 36)
                }
                .disabled(lineSpacing >= NovelReaderViewModel.lineSpacingRange.upperBound)
                .accessibilityLabel("More Line Spacing")
            }
            .foregroundColor(.primary)
            .padding()
            .background(Color(UIColor.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .padding(.horizontal)
    }
}
