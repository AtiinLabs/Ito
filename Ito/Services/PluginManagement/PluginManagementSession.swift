import Foundation
import ito_runner

nonisolated enum PluginManagementFailure: Error, Equatable, Sendable {
    case unsupported
    case authorizationRequired
    case ignored
    case invalidRequest
    case invalidFilter
    case navigationDepthExceeded
    case cursorCycle
    case pageLimitReached
    case staleBinding
    case cancelled
    case failed
}

nonisolated struct PluginManagementPageRequest: Sendable, Equatable {
    let pageID: String
    var params: [String: String] = [:]
    var query: String?
    var filters: [String: String] = [:]
    var cursor: String?

    func wire(now: Date) throws -> PageRequest {
        let request = PageRequest(nowMs: Int64(now.timeIntervalSince1970 * 1000), pageId: pageID,
                                  params: params, cursor: cursor, query: query, filters: filters, limit: 100)
        do { try EnvelopeValidation.request(request) } catch { throw PluginManagementFailure.invalidRequest }
        return request
    }
}

nonisolated struct PluginManagementPagination: Sendable {
    static let pageLimit = 30
    private(set) var pages: [ManagementPage] = []
    private(set) var stopReason: PluginManagementFailure?
    private var seenCursors: Set<Data> = []

    var isComplete: Bool { !pages.isEmpty && pages.last?.nextCursor == nil }
    var nextCursor: String? { stopReason == nil ? pages.last?.nextCursor : nil }

    mutating func append(_ page: ManagementPage) throws {
        guard !isComplete, stopReason == nil else { throw stopReason ?? .ignored }
        if let cursor = page.nextCursor, !seenCursors.insert(Data(cursor.utf8)).inserted {
            stopReason = .cursorCycle
            throw PluginManagementFailure.cursorCycle
        }
        pages.append(page)
        if pages.count == Self.pageLimit, page.nextCursor != nil { stopReason = .pageLimitReached }
    }

    static func validate(filters: [String: String], against page: ManagementPage) throws {
        for (selectedID, selectedValue) in filters {
            guard page.filters.contains(where: { spec in
                guard case .choice(let id, _, let options, _) = spec, id.utf8.elementsEqual(selectedID.utf8) else {
                    return false
                }
                return options.contains { $0.value.utf8.elementsEqual(selectedValue.utf8) }
            }) else { throw PluginManagementFailure.invalidFilter }
        }
    }
}

/// Production implementation delegates each call to the shared fresh-operation sandbox factory.
@MainActor protocol PluginManagementLoading: Sendable {
    func capture(pluginID: String) throws -> PluginOriginBinding
    func check(_ binding: PluginOriginBinding) throws
    func index(binding: PluginOriginBinding) async throws -> ManagementIndex?
    func page(_ request: PageRequest, binding: PluginOriginBinding) async throws -> ManagementPage?
}

/// Visible caller owns scheduling, including search debounce and poll backoff. No work runs on its own.
@MainActor final class PluginManagementSession {
    private struct Frame {
        let binding: PluginOriginBinding
        var request: PluginManagementPageRequest
        var pagination: PluginManagementPagination
    }

    let pluginID: String
    private let loader: any PluginManagementLoading
    private var stack: [Frame] = []
    private var index: (binding: PluginOriginBinding, value: ManagementIndex)?
    private var generation = UUID()
    private var cancelWork: (@MainActor () -> Void)?
    private var isVisible = false
    private var ended = false

    init(pluginID: String, loader: any PluginManagementLoading) {
        self.pluginID = pluginID
        self.loader = loader
    }

    var cachedIndex: ManagementIndex? {
        guard let index, (try? loader.check(index.binding)) != nil else { return nil }
        return index.value
    }

    var currentPage: PluginManagementPagination? {
        guard let frame = stack.last, (try? loader.check(frame.binding)) != nil else { return nil }
        return frame.pagination
    }

    var visibleRefreshPolicy: RefreshPolicy? {
        guard isVisible, let refresh = currentPage?.pages.first?.refresh else { return nil }
        return refresh == .unknown ? .manual : refresh
    }

    func setVisible(_ visible: Bool) {
        isVisible = visible
        if !visible { cancelPending() }
    }

    func cancelPending() {
        generation = UUID()
        cancelWork?()
        cancelWork = nil
    }

    /// Use for acknowledged action effects, settings/account edits and binary changes.
    func invalidate() {
        cancelPending()
        stack.removeAll()
        index = nil
    }

    func end() {
        invalidate()
        isVisible = false
        ended = true
    }

    func loadIndex() async throws -> ManagementIndex {
        let binding = try capture()
        return try await load(binding, operation: { try await $0.index(binding: binding) }) { value in
            index = (binding, value)
            return value
        }
    }

    func open(pageID: String, params: [String: String] = [:]) async throws -> PluginManagementPagination {
        let binding = try capture()
        return try await replace(PluginManagementPageRequest(pageID: pageID, params: params), binding: binding, at: 0)
    }

    func follow(_ navigation: Navigation) async throws -> PluginManagementPagination {
        guard case .page(let id, let params) = navigation else { throw PluginManagementFailure.ignored }
        let frame = try currentFrame()
        guard stack.count <= 6 else { throw PluginManagementFailure.navigationDepthExceeded }
        return try await replace(PluginManagementPageRequest(pageID: id, params: params), binding: frame.binding, at: stack.count)
    }

    func back() throws -> PluginManagementPagination {
        _ = try currentFrame()
        guard stack.count > 1 else { throw PluginManagementFailure.ignored }
        cancelPending()
        stack.removeLast()
        return stack[stack.count - 1].pagination
    }

    func search(_ query: String?) async throws -> PluginManagementPagination {
        let frame = try currentFrame()
        var request = frame.request
        cancelPending()
        if let query, !query.isEmpty {
            guard let search = frame.pagination.pages.first?.search,
                  query.count >= Int(search.minChars) else { throw PluginManagementFailure.ignored }
        }
        request.query = query
        return try await replace(request, binding: frame.binding, at: stack.count - 1)
    }

    func selectFilters(_ filters: [String: String]) async throws -> PluginManagementPagination {
        let frame = try currentFrame()
        var request = frame.request
        request.filters = filters
        return try await replace(request, binding: frame.binding, at: stack.count - 1)
    }

    func refreshVisible() async throws -> PluginManagementPagination {
        guard isVisible, cancelWork == nil else { throw PluginManagementFailure.ignored }
        let frame = try currentFrame()
        return try await replace(frame.request, binding: frame.binding, at: stack.count - 1)
    }

    func loadNext() async throws -> PluginManagementPagination {
        guard cancelWork == nil else { throw PluginManagementFailure.ignored }
        var frame = try currentFrame()
        if let reason = frame.pagination.stopReason { throw reason }
        guard let cursor = frame.pagination.nextCursor else { throw PluginManagementFailure.ignored }
        var request = frame.request
        request.cursor = cursor
        let (wire, binding) = (try request.wire(now: Date()), frame.binding)
        return try await load(binding, operation: { try await $0.page(wire, binding: binding) }) { page in
            do { try frame.pagination.append(page) } catch {
                stack[stack.count - 1] = frame
                throw error
            }
            stack[stack.count - 1] = frame
            return frame.pagination
        }
    }

    private func replace(_ request: PluginManagementPageRequest, binding: PluginOriginBinding,
                         at depth: Int) async throws -> PluginManagementPagination {
        cancelPending()
        if !request.filters.isEmpty {
            guard depth == stack.count - 1, let page = stack.last?.pagination.pages.first else {
                throw PluginManagementFailure.invalidFilter
            }
            try PluginManagementPagination.validate(filters: request.filters, against: page)
        }
        let wire = try request.wire(now: Date())
        return try await load(binding, operation: { try await $0.page(wire, binding: binding) }) { page in
            var pagination = PluginManagementPagination()
            try pagination.append(page)
            stack.replaceSubrange(depth..., with: [Frame(binding: binding, request: request, pagination: pagination)])
            return pagination
        }
    }

    private func currentFrame() throws -> Frame {
        guard let frame = stack.last else { throw PluginManagementFailure.ignored }
        try checkPublication(frame.binding)
        return frame
    }

    private func capture() throws -> PluginOriginBinding {
        guard !ended else { throw PluginManagementFailure.cancelled }
        return try loader.capture(pluginID: pluginID)
    }

    private func checkPublication(_ binding: PluginOriginBinding) throws {
        guard !ended, !Task.isCancelled else { throw PluginManagementFailure.cancelled }
        try loader.check(binding)
    }

    private func load<Value: Sendable, Output>(
        _ binding: PluginOriginBinding,
        operation: @escaping @MainActor (any PluginManagementLoading) async throws -> Value?,
        publish: (Value) throws -> Output
    ) async throws -> Output {
        cancelPending()
        let token = generation
        // Re-capture on every call; a cursor or a pending search cannot borrow a replacement scope.
        guard try capture() == binding else { throw PluginManagementFailure.staleBinding }
        let task = Task {
            try Task.checkCancellation()
            return try await operation(loader)
        }
        cancelWork = { task.cancel() }
        defer { if token == generation { cancelWork = nil } }
        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: { task.cancel() }
        guard token == generation, !Task.isCancelled else { throw PluginManagementFailure.cancelled }
        try checkPublication(binding)
        switch result {
        case .success(let value):
            guard let value else { throw PluginManagementFailure.unsupported }
            return try publish(value)
        case .failure(let error):
            if let failure = error as? PluginManagementFailure { throw failure }
            throw error is CancellationError ? PluginManagementFailure.cancelled : .failed
        }
    }
}
