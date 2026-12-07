import Foundation
import Testing
import ito_runner
@testable import Ito

@MainActor
struct PluginManagementSessionTests {
    @Test func paginationSendsOpaqueCursorAndRejectsCycle() async throws {
        let loader = try Loader()
        loader.respond = { Self.page($0.cursor ?? "first", cursor: "opaque?cursor") }
        let session = loader.session()
        let first = try await session.open(pageID: "provider:page", params: ["entry": "id/a?b"])
        #expect(first.nextCursor == "opaque?cursor")
        await #expect(throws: PluginManagementFailure.cursorCycle) { try await session.loadNext() }
        #expect(loader.requests.map(\.cursor) == [nil, "opaque?cursor"])
        #expect(loader.requests.last?.params == ["entry": "id/a?b"])
        #expect(session.currentPage?.pages.map(\.title) == ["first"])
        #expect(session.currentPage?.isComplete == false)
        #expect(session.currentPage?.stopReason == .cursorCycle)
    }

    @Test func terminalPageIsCompleteButCappedPrefixIsNot() async throws {
        let loader = try Loader()
        loader.respond = { request in
            let pageNumber = (request.cursor.flatMap(Int.init) ?? 0) + 1
            return Self.page("\(pageNumber)", cursor: request.pageId == "finite" && pageNumber == 2 ? nil : "\(pageNumber)")
        }
        let session = loader.session()
        _ = try await session.open(pageID: "finite")
        let complete = try await session.loadNext()
        #expect(complete.isComplete)
        #expect(complete.pages.map(\.title) == ["1", "2"])
        var prefix = try await session.open(pageID: "unbounded")
        for _ in 1..<PluginManagementPagination.pageLimit { prefix = try await session.loadNext() }
        #expect(prefix.isComplete == false)
        #expect(prefix.nextCursor == nil)
        #expect(prefix.stopReason == .pageLimitReached)
        #expect(prefix.pages.last?.title == String(PluginManagementPagination.pageLimit))
        await #expect(throws: PluginManagementFailure.pageLimitReached) { try await session.loadNext() }
    }

    @Test func unsupportedDoesNotPublishAnEmptyPage() async throws {
        let loader = try Loader()
        let session = loader.session()
        await #expect(throws: PluginManagementFailure.unsupported) { try await session.loadIndex() }
        await #expect(throws: PluginManagementFailure.unsupported) { try await session.open(pageID: "unsupported") }
        #expect(session.cachedIndex == nil)
        #expect(session.currentPage == nil)
    }

    @Test func filterIsScopedToCurrentPageAndDoesNotLeakToChild() async throws {
        let loader = try Loader()
        loader.respond = { request in
            let options = [ActionChoiceOption(value: "opaque:book", label: "Book")]
            return Self.page(request.pageId, filters: request.pageId == "root"
                ? [.choice(id: "kind", title: "Kind", options: options, selected: nil)] : [])
        }
        let session = loader.session()
        _ = try await session.open(pageID: "root")
        _ = try await session.selectFilters(["kind": "opaque:book"])
        #expect(loader.requests.last?.filters == ["kind": "opaque:book"])
        _ = try await session.follow(.page(pageId: "child", params: [:]))
        #expect(loader.requests.last?.filters.isEmpty == true)
        await #expect(throws: PluginManagementFailure.invalidFilter) { try await session.selectFilters(["kind": "opaque:book"]) }
        #expect(loader.requests.count == 3)
        #expect(try session.back().pages.first?.title == "root")
    }

    @Test func depthLimitPreventsDispatchAndUnknownNavigationIsIgnored() async throws {
        let loader = try Loader()
        loader.respond = { Self.page($0.pageId) }
        let session = loader.session()
        _ = try await session.open(pageID: "root")
        for depth in 1...6 { _ = try await session.follow(.page(pageId: "child-\(depth)", params: [:])) }
        await #expect(throws: PluginManagementFailure.navigationDepthExceeded) {
            try await session.follow(.page(pageId: "too-deep", params: [:]))
        }
        await #expect(throws: PluginManagementFailure.ignored) { try await session.follow(.unknown) }
        #expect(loader.requests.count == 7)
        #expect(session.currentPage?.pages.first?.title == "child-6")
    }

    @Test func replacedScopeFencesInFlightResponse() async throws {
        let loader = try Loader()
        let gate = PageGate()
        loader.respond = { _ in await gate.hold() }
        let session = loader.session()
        let request = Task { try await session.open(pageID: "old-account") }
        await gate.waitUntilEntered()
        loader.binding.declarationGeneration = UUID()
        gate.release(Self.page("stale"))
        await #expect(throws: PluginManagementFailure.staleBinding) { try await request.value }
        #expect(session.currentPage == nil)
    }

    @Test func newSearchWinsEvenWhenOldRunnerReturnsAfterCancellation() async throws {
        let loader = try Loader()
        let gate = PageGate()
        loader.respond = { request in
            if request.query == "old" { return await gate.hold() }
            return Self.page(request.query ?? "initial")
        }
        let session = loader.session()
        _ = try await session.open(pageID: "root")
        let stale = Task { try await session.search("old") }
        await gate.waitUntilEntered()
        _ = try await session.search("new")
        gate.release(Self.page("stale"))
        await #expect(throws: PluginManagementFailure.cancelled) { try await stale.value }
        #expect(session.currentPage?.pages.first?.title == "new")
    }

    @Test func callerCancellationPreservesPublishedPage() async throws {
        let loader = try Loader()
        let gate = PageGate()
        loader.respond = { request in
            if request.query != nil { return await gate.hold() }
            return Self.page("initial")
        }
        let session = loader.session()
        _ = try await session.open(pageID: "root")
        let pending = Task { try await session.search("cancel") }
        await gate.waitUntilEntered()
        pending.cancel()
        gate.release(Self.page("cancelled"))
        await #expect(throws: PluginManagementFailure.cancelled) { try await pending.value }
        #expect(session.currentPage?.pages.first?.title == "initial")
    }

    private static func page(_ title: String, cursor: String? = nil, filters: [FilterSpec] = []) -> ManagementPage {
        ManagementPage(title: title, sections: [], search: SearchSpec(placeholder: "Search", minChars: 1),
                       filters: filters, actions: [], refresh: .manual, nextCursor: cursor)
    }

    private final class Loader: PluginManagementLoading {
        var binding: PluginOriginBinding
        var respond: (PageRequest) async -> ManagementPage? = { _ in nil }
        private(set) var requests: [PageRequest] = []

        init() throws {
            let base = try PluginServerBase.normalize("https://server.example/base")
            binding = PluginOriginBinding(pluginID: "plugin", scope: PluginServerScope(serverScopeId: "scope",
                serverIdentity: base.identity, accountGeneration: "session", epoch: "epoch"), base: base, consentRevision: "consent")
        }

        func session() -> PluginManagementSession { PluginManagementSession(pluginID: binding.pluginID, loader: self) }
        func capture(pluginID: String) throws -> PluginOriginBinding { binding }
        func check(_ binding: PluginOriginBinding) throws {
            guard binding == self.binding else { throw PluginManagementFailure.staleBinding }
        }
        func index(binding: PluginOriginBinding) async throws -> ManagementIndex? { nil }
        func page(_ request: PageRequest, binding: PluginOriginBinding) async throws -> ManagementPage? {
            requests.append(request)
            return await respond(request)
        }
    }

    @MainActor private final class PageGate {
        private var entered: CheckedContinuation<Void, Never>?
        private var reply: CheckedContinuation<ManagementPage, Never>?

        func hold() async -> ManagementPage {
            await withCheckedContinuation { reply = $0; entered?.resume(); entered = nil }
        }
        func waitUntilEntered() async {
            guard reply == nil else { return }
            await withCheckedContinuation { entered = $0 }
        }
        func release(_ page: ManagementPage) { reply?.resume(returning: page); reply = nil }
    }
}
