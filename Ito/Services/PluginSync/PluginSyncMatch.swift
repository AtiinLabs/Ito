import Foundation
import GRDB
import ito_runner

nonisolated struct PluginMatchApplied: Equatable, Sendable {
    var libraryRemoved = 0
    var markedUnread = 0
    var bookmarksRemoved = 0
    var pagesLowered = 0
    var libraryAdded = 0

    mutating func formUnion(_ other: Self) {
        libraryRemoved += other.libraryRemoved
        markedUnread += other.markedUnread
        bookmarksRemoved += other.bookmarksRemoved
        pagesLowered += other.pagesLowered
        libraryAdded += other.libraryAdded
    }
}

nonisolated enum PluginMatchResult: Equatable, Sendable {
    case applied(PluginMatchApplied)
    /// A transmitted mutation may or may not have landed, so no authoritative snapshot exists. Nothing changed.
    case blockedUnknown
    /// Local state changed after the snapshot began. Nothing was applied.
    case superseded
}

/// One local change Match would make, derived from a fresh complete server entry and local truth.
nonisolated struct PluginMatchPlannedChange: Hashable, Sendable {
    let kind: PluginMatchChangeKind
    let chapterKey: String?
    let page: Int64?

    var topic: PluginSyncTopic {
        switch kind {
        case .removeFromLibrary, .addToLibrary: return .library
        case .markUnread: return .read
        case .removeBookmarks: return .bookmark
        case .lowerPagePosition: return .page
        }
    }
}

/// The single definition of what Match changes. Preview reads it; apply executes it inside the commit
/// transaction, so the confirmed set can never differ from the shown one except by fresh server data.
nonisolated enum PluginSyncMatchPlanner {
    /// Topics Match may lower or remove. Categories are never matched.
    static let matchable: Set<PluginSyncTopic> = [.library, .read, .page, .bookmark]

    /// `allSelectedValuesKnown` for a topic set: every value Match would act on must be known. Unknown
    /// page positions are simply left alone.
    static func valuesKnown(_ remote: RemoteEntryState, topics: Set<PluginSyncTopic>) -> Bool {
        if topics.contains(.library), remote.inLibrary == nil { return false }
        if topics.contains(.read), remote.chapters.contains(where: { $0.read == nil }) { return false }
        if topics.contains(.bookmark), remote.chapters.contains(where: { $0.bookmarked == nil }) { return false }
        return true
    }

    static func plan(remote: RemoteEntryState, media: MediaIdentity, item: LibraryItem?,
                     topics: Set<PluginSyncTopic>, in db: Database) throws -> [PluginMatchPlannedChange] {
        guard let item else {
            guard topics.contains(.library), remote.inLibrary == true, remote.stub != nil else { return [] }
            return [.init(kind: .addToLibrary, chapterKey: nil, page: nil)]
        }
        if topics.contains(.library), remote.inLibrary == false {
            return [.init(kind: .removeFromLibrary, chapterKey: nil, page: nil)]
        }
        var changes: [PluginMatchPlannedChange] = []
        let numbers = Dictionary(PluginSyncLocalState.chapters(item: item).map { ($0.key, $0.number) },
                                 uniquingKeysWith: { first, _ in first })
        for chapter in remote.chapters {
            if topics.contains(.read), chapter.read == false,
               try PluginSyncLocalState.isEffectivelyRead(media: media, key: chapter.key,
                                                          number: numbers[chapter.key] ?? nil, in: db) {
                changes.append(.init(kind: .markUnread, chapterKey: chapter.key, page: nil))
            }
            if topics.contains(.page), media.mediaKind == .manga, let remotePage = chapter.lastPage,
               let local = try PluginSyncLocalState.page(media: media, chapterKey: chapter.key, in: db),
               local > Int64(remotePage) {
                changes.append(.init(kind: .lowerPagePosition, chapterKey: chapter.key, page: Int64(remotePage)))
            }
            if topics.contains(.bookmark), chapter.bookmarked == false,
               try ChapterBookmarkStore.isBookmarked(ChapterBookmarkID(media: media, chapterKey: chapter.key), in: db) {
                changes.append(.init(kind: .removeBookmarks, chapterKey: chapter.key, page: nil))
            }
        }
        return changes
    }

    /// Executes a plan with no-enqueue local writes. Removing the series first makes every other change moot.
    static func apply(_ changes: [PluginMatchPlannedChange], context: PluginDeliveryContext, item: LibraryItem?,
                      known: [ChapterRef], now: Date, in db: Database) throws -> PluginMatchApplied {
        var applied = PluginMatchApplied()
        let media = try PluginSyncLocalState.media(context)
        if changes.contains(where: { $0.kind == .removeFromLibrary }) {
            if let item {
                try LibraryManager.deleteLibraryRecords(item, in: db)
                try PluginSyncStore.recordRemoval(context: context, now: now, in: db)
                applied.libraryRemoved = 1
            }
            return applied
        }
        for change in changes {
            guard let key = change.chapterKey else { continue }
            switch change.kind {
            case .markUnread:
                if try PluginSyncLocalState.writeRead(false, media: media, chapterKey: key, known: known, now: now, in: db) {
                    applied.markedUnread += 1
                }
            case .removeBookmarks:
                let id = ChapterBookmarkID(media: media, chapterKey: key)
                if try ChapterBookmarkStore.setLocal(id, bookmarked: false, now: now, in: db) == .cleared {
                    applied.bookmarksRemoved += 1
                }
            case .lowerPagePosition:
                if let page = change.page, var progress = try PluginSyncLocalState.progress(media: media, in: db),
                   progress.lastReadChapterKey == key {
                    progress.lastReadPosition = Double(page)
                    progress.updatedAt = now
                    try progress.update(db)
                    applied.pagesLowered += 1
                }
            case .removeFromLibrary, .addToLibrary:
                break
            }
        }
        return applied
    }

    static func baselines(_ remote: RemoteEntryState, topics: Set<PluginSyncTopic>) -> [PluginSyncBaselineValue] {
        var values: [PluginSyncBaselineValue] = []
        if topics.contains(.library), let inLibrary = remote.inLibrary {
            values.append(.init(unitKey: "", field: .library, value: inLibrary ? 1 : 0))
        }
        for chapter in remote.chapters {
            if topics.contains(.read), let read = chapter.read {
                values.append(.init(unitKey: chapter.key, field: .read, value: read ? 1 : 0))
            }
            if topics.contains(.page), let page = chapter.lastPage {
                values.append(.init(unitKey: chapter.key, field: .page, value: Int64(page)))
            }
            if topics.contains(.bookmark), let bookmarked = chapter.bookmarked {
                values.append(.init(unitKey: chapter.key, field: .bookmark, value: bookmarked ? 1 : 0))
            }
        }
        return values
    }
}

/// Confirmed Match for one bound series, through the shared gate: close dispatch, quiesce transmitted
/// work, read a fresh complete snapshot, then compare-and-apply in one transaction.
nonisolated final class PluginSyncMatchService: Sendable {
    private let dbPool: DatabasePool
    private let gate: PluginDeliveryGate
    private let transport: any PluginSyncTransport
    private let authorizations: any PluginSyncAuthorizing
    private let authority: any PluginSyncBindingAuthority
    private let now: @Sendable () -> Date
    private let didMerge: @Sendable (MediaIdentity) -> Void

    init(dbPool: DatabasePool, gate: PluginDeliveryGate, transport: any PluginSyncTransport,
         authorizations: any PluginSyncAuthorizing, authority: any PluginSyncBindingAuthority,
         now: @escaping @Sendable () -> Date, didMerge: @escaping @Sendable (MediaIdentity) -> Void) {
        self.dbPool = dbPool
        self.gate = gate
        self.transport = transport
        self.authorizations = authorizations
        self.authority = authority
        self.now = now
        self.didMerge = didMerge
    }

    func match(media: MediaIdentity, mediaKey: String, topics requested: Set<PluginSyncTopic>) async throws -> PluginMatchResult {
        let topics = requested.intersection(PluginSyncMatchPlanner.matchable)
        guard !topics.isEmpty, let authorization = try await authorizations.authorization(pluginID: media.pluginId),
              let support = authorizations.cachedSupport(pluginID: media.pluginId), support.pullScopes.contains(.entry),
              let kind = PluginCompletionKind(rawValue: media.mediaKind.rawValue) else {
            throw PluginSyncServiceError.notAuthorized
        }
        let context: PluginDeliveryContext? = try await dbPool.read { db in
            guard let context = try PluginSyncStore.captureContext(media: media, mediaKey: mediaKey, in: db),
                  topics.isSubset(of: try PluginSyncStore.effectiveTopics(authorization, context: context, inbound: true, in: db))
            else { return nil }
            return context
        }
        guard let context else { throw PluginSyncServiceError.unboundEntry }
        // Dispatch closes and the generation advances before any cancellation or remote read.
        let handle = try await gate.beginMatch(entry: context, expectedScope: context.scope, authorization: authorization)
        do {
            guard try await gate.drainMatch(handle) == .drained else { return .blockedUnknown }
            // The fence is issued only after definitive drain; the fresh read begins strictly after it.
            let fence = try await gate.beginMatchRead(handle)
            let binding = authorization.binding
            var pieces: [RemoteEntryState] = []
            let request = SyncPullRequest(
                nowMs: PluginSyncLocalState.milliseconds(now()), scope: .entry,
                entry: EntryRef(kind: PluginSyncLocalState.wireKind(kind), key: mediaKey),
                topics: PluginSyncWire.topics(topics), limit: 200)
            _ = try await PluginSyncPaginator.read(
                start: request,
                fetch: { try await self.transport.pull($0, binding: binding, purpose: .manualCatalogRefresh,
                                                       permit: { try self.authority.checkBinding(binding) }) },
                page: { response in pieces += response.entries.filter {
                    $0.entry.key == mediaKey && PluginSyncMerge.wireKind($0.entry.kind) == kind } })
            let remote = try Self.combine(pieces, key: mediaKey, kind: kind)
            let (changes, item, known) = try await dbPool.read { db -> ([PluginMatchPlannedChange], LibraryItem?, [ChapterRef]) in
                let item = try PluginSyncLocalState.item(media: media, in: db)
                return (try PluginSyncMatchPlanner.plan(remote: remote.state, media: media, item: item, topics: topics,
                                                        in: db), item, PluginSyncLocalState.chapters(item: item))
            }
            guard let snapshot = PluginMatchSnapshot(
                fence: fence, completePagination: true, chaptersComplete: remote.chaptersComplete,
                identitiesUnambiguous: remote.unambiguous,
                allSelectedValuesKnown: PluginSyncMatchPlanner.valuesKnown(remote.state, topics: topics),
                baselines: PluginSyncMatchPlanner.baselines(remote.state, topics: topics)) else {
                try await gate.abortMatch(handle)
                throw PluginSyncServiceError.incompleteSnapshot
            }
            let box = AppliedBox()
            let at = now()
            let committed = try await gate.commitMatch(handle, snapshot: snapshot, expectedLocalRevision: handle.localRevision,
                                                       topics: topics, now: at) { db in
                box.value = try PluginSyncMatchPlanner.apply(changes, context: context, item: item, known: known, now: at, in: db)
            }
            guard committed else { return .superseded }
            didMerge(media)
            return .applied(box.value)
        } catch {
            try? await gate.abortMatch(handle)
            throw error
        }
    }

    /// Adds the series a confirmed Match found only on the server. Additive, so it needs no Match gate; an
    /// explicit user choice overrides the tombstone left by an earlier local removal.
    func addRemoteEntry(kind: PluginCompletionKind, key: String, authorization: PluginSyncAuthorization) async throws -> Bool {
        let binding = authorization.binding
        var pieces: [RemoteEntryState] = []
        let request = SyncPullRequest(
            nowMs: PluginSyncLocalState.milliseconds(now()), scope: .entry,
            entry: EntryRef(kind: PluginSyncLocalState.wireKind(kind), key: key),
            topics: PluginSyncWire.topics([.library, .read, .page, .bookmark]), limit: 200)
        _ = try await PluginSyncPaginator.read(
            start: request,
            fetch: { try await self.transport.pull($0, binding: binding, purpose: .manualCatalogRefresh,
                                                   permit: { try self.authority.checkBinding(binding) }) },
            page: { response in pieces += response.entries.filter {
                $0.entry.key == key && PluginSyncMerge.wireKind($0.entry.kind) == kind } })
        let remote = try Self.combine(pieces, key: key, kind: kind).state
        let at = now()
        let media = try await dbPool.write { db -> MediaIdentity? in
            let identity = MediaIdentity(pluginId: binding.pluginID, itemId: key, mediaKind: PluginSyncMerge.mediaKind(kind))
            let context = PluginDeliveryContext(
                entry: .init(pluginID: binding.pluginID, mediaKind: kind, mediaKey: key),
                canonicalMediaID: identity.canonicalMediaId, scope: binding.scope)
            try PluginSyncStore.clearTombstone(context: context, in: db)
            guard let (added, item) = try PluginSyncMerge.addMissingEntry(
                remote: remote, kind: kind, pluginID: binding.pluginID, scope: binding.scope,
                authorization: authorization, now: at, in: db) else { return nil }
            let topics = try PluginSyncStore.effectiveTopics(authorization, context: added, inbound: true, in: db)
            _ = try PluginSyncMerge.merge(remote: remote, context: added, item: item, topics: topics, now: at, in: db)
            return identity
        }
        if let media { didMerge(media) }
        return media != nil
    }

    /// One entry's pages combined into a single state. Complete only when the last page says so; ambiguous
    /// when no page answered for the key or a chapter key repeats.
    static func combine(_ pieces: [RemoteEntryState], key: String, kind: PluginCompletionKind) throws
        -> (state: RemoteEntryState, chaptersComplete: Bool, unambiguous: Bool) {
        guard let first = pieces.first, let last = pieces.last else { throw PluginSyncServiceError.incompleteSnapshot }
        var chapters: [RemoteChapterState] = []
        var keys = Set<String>()
        var unambiguous = true
        for piece in pieces {
            for chapter in piece.chapters where !keys.insert(chapter.key).inserted { unambiguous = false }
            chapters += piece.chapters
        }
        let state = RemoteEntryState(
            entry: first.entry, stub: pieces.compactMap(\.stub).first,
            inLibrary: pieces.compactMap(\.inLibrary).last, libraryAddedAtMs: first.libraryAddedAtMs,
            categoryIds: pieces.compactMap(\.categoryIds).last, chapters: chapters,
            chaptersComplete: last.chaptersComplete)
        return (state, last.chaptersComplete, unambiguous)
    }
}

nonisolated final class AppliedBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = PluginMatchApplied()
    var value: PluginMatchApplied {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
