import Combine
import Foundation
import ito_runner

nonisolated struct PluginManagementServerHeader: Equatable, Sendable {
    let address: String
    let account: String?
}

/// A host-owned confirmation to open the approved server (or an HTTPS link) in the system browser.
/// Opening revalidates the captured scope immediately before dispatch.
struct PluginManagementBrowserConfirmation: Identifiable {
    let id = UUID()
    let address: String
    let requiresInsecureTransportConfirmation: Bool
    let launch: @MainActor () throws -> Void
}

/// Produces browser confirmations. The production value delegates to `PluginManagementServerLinkResolver`
/// and the system browser; no cookies, credentials, query or callback is added.
struct PluginManagementBrowserLauncher {
    let server: @MainActor (_ relativePath: String) throws -> PluginManagementBrowserConfirmation
    let external: @MainActor (_ url: URL) throws -> PluginManagementBrowserConfirmation

    static func system(pluginID: String, resolver: PluginManagementServerLinkResolver,
                       open: @escaping @MainActor (URL) -> Void) -> PluginManagementBrowserLauncher {
        PluginManagementBrowserLauncher(
            server: { path in
                let target = try resolver.target(pluginID: pluginID, relativePath: path)
                return PluginManagementBrowserConfirmation(
                    address: target.approvedBaseURL.absoluteString,
                    requiresInsecureTransportConfirmation: target.requiresInsecureTransportConfirmation,
                    launch: { open(try resolver.revalidateBeforeDispatch(target)) })
            },
            external: { url in
                guard url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty,
                      url.user == nil, url.password == nil else { throw PluginManagementFailure.invalidRequest }
                return PluginManagementBrowserConfirmation(address: host, requiresInsecureTransportConfirmation: false,
                                                           launch: { open(url) })
            })
    }
}

@MainActor
final class PluginManagementViewModel: ObservableObject {
    enum LoadState: Equatable { case idle, loading, failed(PluginManagementFailure) }

    /// One page of the session's stack, as the user navigated to it.
    struct Level {
        let pageID: String
        let params: [String: String]
        fileprivate(set) var pagination: PluginManagementPagination
        var page: ManagementPage? { pagination.pages.first }
    }

    static let searchDebounce: TimeInterval = 0.4

    @Published private(set) var index: ManagementIndex?
    @Published private(set) var levels: [Level] = []
    @Published private(set) var loadState: LoadState = .idle
    @Published private(set) var isRefreshing = false
    @Published private(set) var isLoadingMore = false
    /// A reload failed while earlier content remains visible; that content is stale.
    @Published private(set) var staleFailure: PluginManagementFailure?
    @Published private(set) var isRefreshPaused = false
    @Published private(set) var selectedEntryID: String?
    @Published private(set) var query = ""
    @Published private(set) var filterSelection: [String: String] = [:]
    @Published private(set) var runningActionID: String?
    @Published private(set) var result: PluginActionResultPresentation?
    @Published private(set) var awaitingStatusRefresh = false
    @Published private(set) var isReleasingOutcome = false
    /// An earlier request's outcome is unknown and holds this server's actions. Read from the durable gate on
    /// every appear, refresh and action, so it never depends on a banner that was dismissed.
    @Published private(set) var needsServerCheck = false
    @Published var browserConfirmation: PluginManagementBrowserConfirmation?

    let header: PluginManagementServerHeader?
    private(set) var pendingSearch: Task<Void, Never>?

    private let session: PluginManagementSession
    private let actions: any PluginActionServicing
    private let browser: PluginManagementBrowserLauncher
    private let openEntryHandler: (@MainActor (EntryRef) -> Void)?
    private let now: @MainActor () -> TimeInterval
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private var schedule = PluginManagementRefreshSchedule()
    private var pollTask: Task<Void, Never>?
    private var isVisible = false
    private var isActive = true

    var pluginID: String { session.pluginID }

    init(session: PluginManagementSession,
         actions: any PluginActionServicing,
         browser: PluginManagementBrowserLauncher,
         header: PluginManagementServerHeader? = nil,
         openEntry: (@MainActor (EntryRef) -> Void)? = nil,
         now: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
             try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
         }) {
        self.session = session
        self.actions = actions
        self.browser = browser
        self.header = header
        self.openEntryHandler = openEntry
        self.now = now
        self.sleep = sleep
    }

    // MARK: Derived state

    /// First batch carries the page's metadata, filters, actions and refresh policy.
    var page: ManagementPage? { levels.last?.page }
    var pagination: PluginManagementPagination? { levels.last?.pagination }
    var depth: Int { levels.count }
    var isShowingPage: Bool { !levels.isEmpty }
    var hasContent: Bool { index != nil || !levels.isEmpty }
    var stopReason: PluginManagementFailure? { pagination?.stopReason }

    func canActivate(_ navigation: Navigation?) -> Bool {
        switch navigation {
        case .page?, .serverLink?, .externalLink?: return true
        case .entry?: return openEntryHandler != nil
        case .unknown?, nil: return false
        }
    }

    static func message(for failure: PluginManagementFailure) -> String {
        switch failure {
        case .unsupported: return String(localized: "This source doesn't offer server management.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .authorizationRequired:
            return String(localized: "Ito needs your permission to reach this server. Open Server Access to continue.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .staleBinding: return String(localized: "The server or account changed. Reopen Manage Server to continue.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .navigationDepthExceeded: return String(localized: "This page is nested too deeply to open.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .invalidRequest, .invalidFilter: return String(localized: "The server can't use this request.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .cursorCycle, .pageLimitReached: return String(localized: "Ito stopped loading more results.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .ignored, .cancelled, .failed: return String(localized: "Couldn't load this from the server.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        }
    }

    // MARK: Lifecycle

    func appear() async {
        let wasVisible = isVisible
        isVisible = true
        session.setVisible(true)
        await refreshCheckState()
        guard !wasVisible else {
            scheduleRefresh()
            return
        }
        if pagination != nil {
            await refresh()
        } else {
            await loadIndex()
        }
        scheduleRefresh()
    }

    func disappear() {
        isVisible = false
        cancelTimers()
        session.setVisible(false)
    }

    /// Retires the session permanently. The owner calls this when the management destination is released,
    /// not on an ordinary disappear (which keeps the session for a quick return).
    func end() {
        isVisible = false
        cancelTimers()
        session.end()
    }

    /// Polling runs only while the app is active; resuming continues the same window.
    func setActive(_ active: Bool) {
        isActive = active
        if active { scheduleRefresh() } else { cancelPoll() }
    }

    // MARK: Loading

    func loadIndex() async {
        if index == nil { loadState = .loading }
        do {
            index = try await session.loadIndex()
            loadState = .idle
            staleFailure = nil
        } catch {
            fail(error)
        }
    }

    func openEntry(_ id: String) async {
        selectedEntryID = id
        await navigate(pageID: id, params: [:], replacingLevels: true) {
            try await self.session.open(pageID: id)
        }
    }

    func select(_ navigation: Navigation) async {
        switch navigation {
        case .page(let pageID, let params):
            await navigate(pageID: pageID, params: params, replacingLevels: false) {
                try await self.session.follow(navigation)
            }
        case .serverLink(let relativePath):
            prepareBrowser { try self.browser.server(relativePath) }
        case .externalLink(let raw):
            prepareBrowser {
                guard let url = URL(string: raw) else { throw PluginManagementFailure.invalidRequest }
                return try self.browser.external(url)
            }
        case .entry(let entry):
            openEntryHandler?(entry)
        case .unknown:
            break
        }
    }

    func back() { pop(to: depth - 1) }

    /// Native navigation pops (system Back, swipe-back) and the custom regular-width Back land here.
    /// The session stays the source of truth: every popped level is a `session.back()`. Idempotent.
    func pop(to target: Int) {
        guard target >= 0, target < levels.count else { return }
        if target == 0 {
            leavePage()
            return
        }
        do {
            var restored: PluginManagementPagination?
            while levels.count > target {
                restored = try session.back()
                levels.removeLast()
            }
            resetForNavigation()
            if let restored { apply(restored, syncFilters: true) }
            scheduleRefresh()
        } catch {
            fail(error)
        }
    }

    func updateQuery(_ text: String) {
        query = text
        pendingSearch?.cancel()
        guard let minChars = page?.search?.minChars else { return }
        pendingSearch = Task { [weak self] in
            guard let self else { return }
            do { try await self.sleep(Self.searchDebounce) } catch { return }
            guard !Task.isCancelled else { return }
            await self.commitQuery(text, minChars: Int(minChars))
        }
    }

    func selectFilter(id: String, value: String?) async {
        var selection = filterSelection
        selection[id] = value
        do {
            let result = try await session.selectFilters(selection)
            filterSelection = selection
            apply(result, syncFilters: false)
        } catch {
            fail(error)
        }
    }

    func loadMore() async {
        guard pagination?.nextCursor != nil, !isLoadingMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            apply(try await session.loadNext(), syncFilters: false)
        } catch {
            if let current = session.currentPage, !levels.isEmpty { levels[levels.count - 1].pagination = current }
            fail(error)
        }
    }

    /// Explicit retry, pull-to-refresh and visible polling all land here.
    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        await refreshCheckState()
        guard pagination != nil else {
            await loadIndex()
            return
        }
        do {
            apply(try await session.refreshVisible(), syncFilters: false)
            schedule.recordSuccess()
            awaitingStatusRefresh = false
        } catch {
            if isReportable(error) { schedule.recordFailure() }
            fail(error)
        }
        isRefreshPaused = schedule.isPaused
        scheduleRefresh()
    }

    /// Retry the last thing the user asked for.
    func retry() async {
        if isShowingPage {
            await refresh()
        } else if let context = levels.last {
            await navigate(pageID: context.pageID, params: context.params, replacingLevels: true) {
                try await self.session.open(pageID: context.pageID, params: context.params)
            }
        } else if let id = selectedEntryID {
            await openEntry(id)
        } else {
            await loadIndex()
        }
    }

    func resumeRefresh() async {
        schedule.resume(now: now())
        isRefreshPaused = false
        await refresh()
    }

    // MARK: Actions

    func invoke(_ action: ActionDescriptor, row: Row? = nil) async {
        guard action.enabled, runningActionID == nil, let context = levels.last else { return }
        let target: ActionTarget
        if let row {
            target = ActionTarget.row(pageId: context.pageID, rowId: row.id, params: context.params)
        } else {
            target = ActionTarget.page(pageId: context.pageID, params: context.params)
        }
        runningActionID = action.id
        result = nil
        cancelPoll()
        var effects: [ActionEffect] = []
        var shouldReload = true
        do {
            let outcome = try await actions.invoke(pluginID: session.pluginID, query: ActionsQuery(target: target),
                                                   actionID: action.id, entry: nil)
            result = PluginActionResultPresentation(result: outcome)
            effects = outcome.effects
        } catch {
            result = PluginActionResultPresentation(failure: error)
            shouldReload = result != nil
        }
        runningActionID = nil
        await refreshCheckState()
        if shouldReload { await applyEffects(effects) } else { scheduleRefresh() }
    }

    /// A toggle accessory runs the row's own action; its state changes only when the server says so.
    func setToggle(row: Row, actionID: String) async {
        guard let action = row.actions.first(where: { $0.id == actionID }) else { return }
        await invoke(action, row: row)
    }

    func dismissResult() { result = nil }

    /// "I've Checked the Server": releases the hold an unconfirmed or started action left on this server. The
    /// person's attestation is all this records; it does not mean the request finished, and nothing is undone.
    func acknowledgeUnknownOutcome() async {
        guard needsServerCheck, !isReleasingOutcome else { return }
        isReleasingOutcome = true
        defer { isReleasingOutcome = false }
        do {
            try await actions.acknowledgeUnknownOutcome(pluginID: session.pluginID)
            result = .releasedAfterCheck
            needsServerCheck = false
            await refresh()
        } catch {
            if let failure = PluginActionResultPresentation(failure: error) { result = failure }
            await refreshCheckState()
        }
    }

    /// A failed read leaves the last known state; a changed server clears it (the old hold belongs to the old scope).
    func refreshCheckState() async {
        do {
            needsServerCheck = try await actions.serverNeedsCheck(pluginID: session.pluginID)
        } catch PluginActionFailure.scopeChanged {
            needsServerCheck = false
        } catch {
            return
        }
    }

    // MARK: Browser handoff

    func confirmBrowser() {
        guard let confirmation = browserConfirmation else { return }
        browserConfirmation = nil
        do {
            try confirmation.launch()
            awaitingStatusRefresh = true
        } catch {
            fail(error)
        }
    }

    func cancelBrowser() { browserConfirmation = nil }

    // MARK: Internals

    private func prepareBrowser(_ make: () throws -> PluginManagementBrowserConfirmation) {
        do { browserConfirmation = try make() } catch { fail(error) }
    }

    private func navigate(pageID: String, params: [String: String], replacingLevels: Bool,
                          operation: @MainActor () async throws -> PluginManagementPagination) async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            let value = try await operation()
            let level = Level(pageID: pageID, params: params, pagination: value)
            if replacingLevels { levels = [level] } else { levels.append(level) }
            resetForNavigation()
            apply(value, syncFilters: true)
        } catch {
            fail(error)
        }
        scheduleRefresh()
    }

    private func commitQuery(_ text: String, minChars: Int) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty || trimmed.count >= minChars else { return }
        do {
            apply(try await session.search(trimmed.isEmpty ? nil : trimmed), syncFilters: false)
        } catch {
            fail(error)
        }
    }

    private func applyEffects(_ effects: [ActionEffect]) async {
        for case .openPage(let pageID, let params) in effects {
            await select(.page(pageId: pageID, params: params))
            return
        }
        if effects.contains(.reloadIndex) {
            do { index = try await session.loadIndex() } catch { fail(error) }
        }
        await refresh()
    }

    private func apply(_ value: PluginManagementPagination, syncFilters: Bool) {
        guard !levels.isEmpty else { return }
        levels[levels.count - 1].pagination = value
        staleFailure = nil
        loadState = .idle
        if syncFilters {
            var selection: [String: String] = [:]
            for case .choice(let id, _, _, let selected?) in value.pages.first?.filters ?? [] { selection[id] = selected }
            filterSelection = selection
        }
    }

    private func resetForNavigation() {
        pendingSearch?.cancel()
        query = ""
        result = nil
        awaitingStatusRefresh = false
        schedule.reset()
        isRefreshPaused = false
    }

    private func leavePage() {
        cancelTimers()
        session.invalidate()
        levels = []
        selectedEntryID = nil
        query = ""
        result = nil
        staleFailure = nil
        schedule.reset()
        isRefreshPaused = false
    }

    private func isReportable(_ error: Error) -> Bool {
        guard let failure = error as? PluginManagementFailure else { return true }
        return failure != .ignored && failure != .cancelled
    }

    private func fail(_ error: Error) {
        let failure = error as? PluginManagementFailure ?? .failed
        switch failure {
        case .ignored, .cancelled, .cursorCycle, .pageLimitReached:
            return
        case .staleBinding, .unsupported:
            cancelTimers()
            session.invalidate()
            index = nil
            levels = []
            loadState = .failed(failure)
        default:
            if hasContent { staleFailure = failure } else { loadState = .failed(failure) }
        }
    }

    private func scheduleRefresh() {
        cancelPoll()
        guard isVisible, isActive, pagination != nil, runningActionID == nil,
              let delay = schedule.nextDelay(policy: session.visibleRefreshPolicy, now: now()) else {
            isRefreshPaused = schedule.isPaused
            return
        }
        pollTask = Task { [weak self] in
            guard let self else { return }
            do { try await self.sleep(delay) } catch { return }
            guard !Task.isCancelled else { return }
            await self.refresh()
        }
    }

    private func cancelPoll() {
        pollTask?.cancel()
        pollTask = nil
    }

    private func cancelTimers() {
        cancelPoll()
        pendingSearch?.cancel()
        pendingSearch = nil
    }
}
