import Foundation
import GRDB
import ito_runner

/// Deterministic, process-stable digest used to tie a confirmation to what was previewed.
private nonisolated func previewDigest(_ parts: [String]) -> String {
    var hash: UInt64 = 0xcbf29ce484222325
    for part in parts {
        for byte in part.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        hash = (hash ^ 0x1F) &* 0x100000001b3
    }
    return String(hash, radix: 16)
}

extension PluginSyncService: PluginSyncReviewServicing {
    private static let separator = "\u{1F}"

    /// Throws `PluginOriginError.staleBinding` unless `expected` is still the current consented binding.
    private func authorization(for expected: PluginOriginBinding) async throws -> PluginSyncAuthorization {
        try authority.checkBinding(expected)
        guard let authorization = try await authorizations.authorization(pluginID: expected.pluginID),
              authorization.binding == expected else { throw PluginOriginError.staleBinding }
        return authorization
    }

    private func effective(_ authorization: PluginSyncAuthorization, inbound: Bool) async throws -> Set<PluginSyncTopic> {
        let context = PluginSyncWire.libraryContext(pluginID: authorization.binding.pluginID, scope: authorization.binding.scope)
        return try await dbPool.read { db in
            try PluginSyncStore.effectiveTopics(authorization, context: context, inbound: inbound, in: db)
        }
    }

    // MARK: - Waiting changes

    func queuedChanges(expected: PluginOriginBinding) async throws -> [PluginSyncQueuedChange] {
        try authority.checkBinding(expected)
        let scopeID = expected.scope.serverScopeId
        let pluginID = expected.pluginID
        return try await dbPool.read { db in
            let sync = try PluginSyncIntent.fetchAll(db, sql: """
                SELECT * FROM pluginSyncOutbox WHERE pluginId = ? AND serverScopeId = ? ORDER BY intentSequence
                """, arguments: [pluginID, scopeID])
            let completion = try PluginCompletionIntent.fetchAll(db, sql: """
                SELECT * FROM pluginCompletionOutbox WHERE pluginId = ? AND serverScopeId = ? ORDER BY intentSequence
                """, arguments: [pluginID, scopeID])
            func describe(id: String, kind: PluginCompletionKind, canonical: String, mediaKey: String, unit: String,
                          topic: PluginSyncSendTopic, status: PluginCompletionStatus, reason: PluginCompletionPauseReason?,
                          failures: Int, next: Date) throws -> PluginSyncQueuedChange {
                let media = MediaIdentity(pluginId: pluginID, canonicalMediaId: canonical, mediaKind: PluginSyncMerge.mediaKind(kind))
                let item = try PluginSyncLocalState.item(media: media, in: db)
                let page = topic == .pageProgress ? try PluginSyncLocalState.page(media: media, chapterKey: unit, in: db) : nil
                return PluginSyncQueuedChange(
                    id: id, title: item?.title ?? mediaKey, topic: topic,
                    chapterLabel: unit.isEmpty ? nil : PluginSyncLocalState.chapterLabels(item: item)[unit],
                    page: page.map(Int.init), pauseReason: status == .paused ? reason : nil,
                    failureCount: failures, nextAttempt: status == .pending ? next : nil)
            }
            var changes: [PluginSyncQueuedChange] = []
            for row in sync {
                let topic: PluginSyncSendTopic
                switch row.topic {
                case .library: topic = .library
                case .categories: topic = .categories
                case .read: topic = .readState
                case .page: topic = .pageProgress
                case .bookmark: topic = .bookmarks
                }
                changes.append(try describe(id: "sync:\(row.id)", kind: row.mediaKind, canonical: row.canonicalMediaId,
                    mediaKey: row.mediaKey, unit: row.unitKey, topic: topic, status: row.status,
                    reason: row.pauseReason, failures: row.attemptCount, next: row.nextAttemptAt))
            }
            for row in completion {
                changes.append(try describe(id: "completion:\(row.id)", kind: row.kind, canonical: row.canonicalMediaId,
                    mediaKey: row.mediaKey, unit: row.unitKey, topic: .readState, status: row.status,
                    reason: row.pauseReason, failures: row.attemptCount, next: row.nextAttemptAt))
            }
            return changes
        }
    }

    // MARK: - Send My Library

    private struct LibraryCandidate: Sendable {
        let kind: PluginCompletionKind
        let key: String
        let canonical: String
    }

    private func libraryCandidates(_ authorization: PluginSyncAuthorization) async throws
        -> (add: [LibraryCandidate], already: Int) {
        guard try await effective(authorization, inbound: false).contains(.library) else {
            throw PluginSyncServiceError.notAuthorized
        }
        let scope = authorization.binding.scope
        let pluginID = authorization.binding.pluginID
        return try await dbPool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT mediaKind, mediaKey, canonicalMediaId FROM pluginSyncEntryBinding
                WHERE pluginId = ? AND serverScopeId = ? AND unitKey = '' ORDER BY mediaKind, mediaKey
                """, arguments: [pluginID, scope.serverScopeId])
            var add: [LibraryCandidate] = []
            var already = 0
            for row in rows {
                guard let kind = PluginCompletionKind(rawValue: row["mediaKind"]) else { continue }
                let candidate = LibraryCandidate(kind: kind, key: row["mediaKey"], canonical: row["canonicalMediaId"])
                let media = MediaIdentity(pluginId: pluginID, canonicalMediaId: candidate.canonical,
                                          mediaKind: PluginSyncMerge.mediaKind(kind))
                guard try PluginSyncLocalState.item(media: media, in: db) != nil else { continue }
                let context = PluginDeliveryContext(entry: .init(pluginID: pluginID, mediaKind: kind, mediaKey: candidate.key),
                                                    canonicalMediaID: candidate.canonical, scope: scope)
                if try PluginSyncStore.baseline(context: context, unitKey: "", field: .library, in: db) == 1 {
                    already += 1
                } else {
                    add.append(candidate)
                }
            }
            return (add, already)
        }
    }

    func sendLibraryPreview(expected: PluginOriginBinding) async throws -> PluginSendLibraryPreview {
        let authorization = try await authorization(for: expected)
        let (add, already) = try await libraryCandidates(authorization)
        return PluginSendLibraryPreview(
            addCount: add.count, alreadyOnServerCount: already,
            revision: previewDigest(add.map { "\($0.kind.rawValue):\($0.key)" }))
    }

    func sendLibrary(expected: PluginOriginBinding, preview: PluginSendLibraryPreview) async throws {
        let authorization = try await authorization(for: expected)
        let (add, already) = try await libraryCandidates(authorization)
        guard add.count == preview.addCount, already == preview.alreadyOnServerCount,
              previewDigest(add.map { "\($0.kind.rawValue):\($0.key)" }) == preview.revision else {
            throw PluginSyncServiceError.previewSuperseded
        }
        let scope = expected.scope
        let at = now()
        try await dbPool.write { db in
            for candidate in add {
                let context = PluginDeliveryContext(
                    entry: .init(pluginID: expected.pluginID, mediaKind: candidate.kind, mediaKey: candidate.key),
                    canonicalMediaID: candidate.canonical, scope: scope)
                // Library membership only: no read history, ratings, notes or dates are queued.
                _ = try PluginSyncStore.noteLocalMutation(context: context, in: db)
                _ = try PluginSyncStore.enqueue(context: context, topic: .library, now: at,
                                                authorization: authorization, in: db)
            }
        }
        wake()
    }

    // MARK: - Match server state

    private struct MatchEntry: Sendable {
        let kind: PluginCompletionKind
        let key: String
        let canonical: String?
        var remote: RemoteEntryState?
        var item: LibraryItem?
        var changes: [PluginMatchPlannedChange] = []
    }

    private func hasUnknown(pluginID: String, scopeID: String) async throws -> Bool {
        try await dbPool.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM pluginDeliveryEntry WHERE pluginId = ? AND serverScopeId = ? AND mode = 'blockedUnknown')
                    OR EXISTS(SELECT 1 FROM pluginDeliveryLease WHERE pluginId = ? AND serverScopeId = ? AND state = 'uncertain')
                """, arguments: [pluginID, scopeID, pluginID, scopeID]) ?? false
        }
    }

    private func fetchEntry(_ kind: PluginCompletionKind, _ key: String, binding: PluginOriginBinding,
                            topics: Set<PluginSyncTopic>) async throws -> RemoteEntryState? {
        var pieces: [RemoteEntryState] = []
        let request = SyncPullRequest(
            nowMs: PluginSyncLocalState.milliseconds(now()), scope: .entry,
            entry: EntryRef(kind: PluginSyncLocalState.wireKind(kind), key: key),
            topics: PluginSyncWire.topics(topics), limit: 200)
        _ = try await PluginSyncPaginator.read(
            start: request,
            fetch: { try await self.transport.pull($0, binding: binding, purpose: .manualCatalogRefresh,
                                                   permit: { try self.authority.checkBinding(binding) }) },
            page: { response in pieces += response.entries.filter {
                $0.entry.key == key && PluginSyncMerge.wireKind($0.entry.kind) == kind } })
        guard !pieces.isEmpty else { return nil }
        let combined = try PluginSyncMatchService.combine(pieces, key: key, kind: kind)
        guard combined.chaptersComplete, combined.unambiguous else { throw PluginSyncServiceError.incompleteSnapshot }
        return combined.state
    }

    /// The fresh, complete server state of every series Match could change, planned against local truth.
    private func collectMatch(_ authorization: PluginSyncAuthorization, topics: Set<PluginSyncTopic>) async throws -> [MatchEntry] {
        let binding = authorization.binding
        let scope = binding.scope
        let pluginID = binding.pluginID
        var listed: [PluginSyncEntryID: [RemoteEntryState]] = [:]
        let library = SyncPullRequest(nowMs: PluginSyncLocalState.milliseconds(now()), scope: .library,
                                      topics: PluginSyncWire.topics(topics), limit: 200)
        _ = try await PluginSyncPaginator.read(
            start: library,
            fetch: { try await self.transport.pull($0, binding: binding, purpose: .manualCatalogRefresh,
                                                   permit: { try self.authority.checkBinding(binding) }) },
            page: { response in
                for entry in response.entries {
                    guard let kind = PluginSyncMerge.wireKind(entry.entry.kind) else { continue }
                    listed[PluginSyncEntryID(kind: kind, key: entry.entry.key), default: []].append(entry)
                }
            })
        let bound = try await dbPool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT mediaKind, mediaKey, canonicalMediaId FROM pluginSyncEntryBinding
                WHERE pluginId = ? AND serverScopeId = ? AND unitKey = '' ORDER BY mediaKind, mediaKey
                """, arguments: [pluginID, scope.serverScopeId]).compactMap { row -> (PluginSyncEntryID, String)? in
                guard let kind = PluginCompletionKind(rawValue: row["mediaKind"]) else { return nil }
                return (PluginSyncEntryID(kind: kind, key: row["mediaKey"]), row["canonicalMediaId"])
            }
        }
        var entries: [MatchEntry] = []
        var seen = Set<PluginSyncEntryID>()
        for (id, canonical) in bound {
            seen.insert(id)
            // A listing that omits the series, or lists its chapters partially, is not authoritative: read it afresh.
            var remote: RemoteEntryState?
            if let pieces = listed[id], let combined = try? PluginSyncMatchService.combine(pieces, key: id.key, kind: id.kind),
               combined.chaptersComplete, combined.unambiguous {
                remote = combined.state
            } else if authorizations.cachedSupport(pluginID: pluginID)?.pullScopes.contains(.entry) == true {
                remote = try await fetchEntry(id.kind, id.key, binding: binding, topics: topics)
            }
            entries.append(MatchEntry(kind: id.kind, key: id.key, canonical: canonical, remote: remote))
        }
        for (id, pieces) in listed where !seen.contains(id) {
            if let combined = try? PluginSyncMatchService.combine(pieces, key: id.key, kind: id.kind) {
                entries.append(MatchEntry(kind: id.kind, key: id.key, canonical: nil, remote: combined.state))
            }
        }
        let collected = entries
        return try await dbPool.read { db in
            try collected.map { entry in
                var entry = entry
                guard let remote = entry.remote else { return entry }
                let media = MediaIdentity(pluginId: pluginID, canonicalMediaId: entry.canonical
                    ?? MediaIdentity(pluginId: pluginID, itemId: entry.key, mediaKind: PluginSyncMerge.mediaKind(entry.kind)).canonicalMediaId,
                    mediaKind: PluginSyncMerge.mediaKind(entry.kind))
                entry.item = try PluginSyncLocalState.item(media: media, in: db)
                // An unbound series that only matches a saved one by key is never touched.
                if entry.canonical == nil, entry.item != nil { return entry }
                guard PluginSyncMatchPlanner.valuesKnown(remote, topics: topics) else { return entry }
                entry.changes = try PluginSyncMatchPlanner.plan(remote: remote, media: media, item: entry.item,
                                                                topics: topics, in: db)
                return entry
            }
        }
    }

    private func localRevisions(_ keys: [PluginSyncEntryID], scope: PluginServerScope, pluginID: String) async throws -> [String] {
        try await dbPool.read { db in
            try keys.map { id in
                let revision = try Int64.fetchOne(db, sql: """
                    SELECT localRevision FROM pluginDeliveryEntry WHERE pluginId = ? AND serverScopeId = ?
                        AND mediaKind = ? AND mediaKey = ?
                    """, arguments: [pluginID, scope.serverScopeId, id.kind.rawValue, id.key]) ?? -1
                return "\(id.kind.rawValue):\(id.key):\(revision)"
            }
        }
    }

    private static func ids(for entry: MatchEntry, _ change: PluginMatchPlannedChange) -> String {
        [String(describing: change.kind), entry.kind.rawValue, entry.key, change.chapterKey ?? ""].joined(separator: separator)
    }

    func matchPreview(expected: PluginOriginBinding) async throws -> PluginMatchPreviewResult {
        let authorization = try await authorization(for: expected)
        guard let support = authorizations.cachedSupport(pluginID: expected.pluginID), support.pullScopes.contains(.library) else {
            throw PluginSyncServiceError.unsupported
        }
        let topics = try await effective(authorization, inbound: true).intersection(PluginSyncMatchPlanner.matchable)
        guard !topics.isEmpty else { throw PluginSyncServiceError.notAuthorized }
        if try await hasUnknown(pluginID: expected.pluginID, scopeID: expected.scope.serverScopeId) { return .blockedUnknown }
        let collected = try await collectMatch(authorization, topics: topics).filter { !$0.changes.isEmpty }
        let ordered = collected.map { PluginSyncEntryID(kind: $0.kind, key: $0.key) }
            .sorted { ($0.kind.rawValue, $0.key) < ($1.kind.rawValue, $1.key) }
        let revisions = try await localRevisions(ordered, scope: expected.scope, pluginID: expected.pluginID)
        var byKind: [PluginMatchChangeKind: [PluginMatchChange]] = [:]
        for entry in collected {
            let labels = PluginSyncLocalState.chapterLabels(item: entry.item)
            for change in entry.changes {
                byKind[change.kind, default: []].append(PluginMatchChange(
                    id: Self.ids(for: entry, change), title: entry.item?.title ?? entry.remote?.stub?.title ?? entry.key,
                    chapterLabel: change.chapterKey.flatMap { labels[$0] }))
            }
        }
        let groups = PluginMatchChangeKind.allCases.compactMap { kind in
            byKind[kind].map { PluginMatchChangeGroup(kind: kind, changes: $0) }
        }
        return .ready(PluginMatchPreview(groups: groups, revision: previewDigest(revisions)))
    }

    func applyMatch(expected: PluginOriginBinding, preview: PluginMatchPreview) async throws -> PluginMatchApplyResult {
        let authorization = try await authorization(for: expected)
        var affected: [PluginSyncEntryID: Set<PluginSyncTopic>] = [:]
        var additions = Set<PluginSyncEntryID>()
        for group in preview.groups {
            for change in group.changes {
                let parts = change.id.components(separatedBy: Self.separator)
                guard parts.count == 4, let kind = PluginCompletionKind(rawValue: parts[1]) else { continue }
                let id = PluginSyncEntryID(kind: kind, key: parts[2])
                if group.kind == .addToLibrary { additions.insert(id); continue }
                let topic: PluginSyncTopic
                switch group.kind {
                case .removeFromLibrary: topic = .library
                case .markUnread: topic = .read
                case .removeBookmarks: topic = .bookmark
                case .lowerPagePosition: topic = .page
                case .addToLibrary: continue
                }
                affected[id, default: []].insert(topic)
            }
        }
        let all = Array(Set(affected.keys).union(additions)).sorted { ($0.kind.rawValue, $0.key) < ($1.kind.rawValue, $1.key) }
        let current = try await localRevisions(all, scope: expected.scope, pluginID: expected.pluginID)
        guard previewDigest(current) == preview.revision else { return .superseded }
        if try await hasUnknown(pluginID: expected.pluginID, scopeID: expected.scope.serverScopeId) { return .blockedUnknown }
        for id in additions where affected[id] == nil {
            guard try await match.addRemoteEntry(kind: id.kind, key: id.key, authorization: authorization) else { return .superseded }
        }
        for (id, topics) in affected.sorted(by: { ($0.key.kind.rawValue, $0.key.key) < ($1.key.kind.rawValue, $1.key.key) }) {
            let canonical = try await dbPool.read { db in
                try String.fetchOne(db, sql: """
                    SELECT canonicalMediaId FROM pluginSyncEntryBinding WHERE pluginId = ? AND serverScopeId = ?
                        AND mediaKind = ? AND mediaKey = ? AND unitKey = ''
                    """, arguments: [expected.pluginID, expected.scope.serverScopeId, id.kind.rawValue, id.key])
            }
            guard let canonical else { return .superseded }
            let media = MediaIdentity(pluginId: expected.pluginID, canonicalMediaId: canonical,
                                      mediaKind: PluginSyncMerge.mediaKind(id.kind))
            switch try await match.match(media: media, mediaKey: id.key, topics: topics) {
            case .applied: continue
            case .blockedUnknown: return .blockedUnknown
            case .superseded: return .superseded
            }
        }
        return .applied
    }

    // MARK: - Categories

    func remoteCategories(expected: PluginOriginBinding) async throws -> [PluginRemoteCategory] {
        let authorization = try await authorization(for: expected)
        guard authorizations.cachedSupport(pluginID: expected.pluginID)?.remoteCategories == true,
              let categories = try await transport.categories(binding: authorization.binding) else {
            throw PluginSyncServiceError.unsupported
        }
        // Ids are opaque and may be any non-empty string, including "0"; an empty or repeated id is ambiguous.
        var seen = Set<String>()
        for category in categories where category.id.isEmpty || !seen.insert(category.id).inserted {
            throw PluginSyncServiceError.incompleteSnapshot
        }
        return categories.map { PluginRemoteCategory(id: $0.id, name: $0.name) }
    }

    // MARK: - Unknown outcomes

    func unknownOutcomes(expected: PluginOriginBinding) async throws -> [PluginSyncUnknownOutcome] {
        try authority.checkBinding(expected)
        let pluginID = expected.pluginID
        let leases = try await gate.unknownLeases(pluginID: pluginID, expectedScope: expected.scope)
        return try await dbPool.read { db in
            var series: [PluginSyncUnknownOutcome] = []
            var serverWide: [PluginSyncUnknownOutcome] = []
            for lease in leases {
                guard let entry = lease.entry else {
                    serverWide.append(PluginSyncUnknownOutcome(id: lease.token, title: nil, waitingCount: 0))
                    continue
                }
                let mediaKind = PluginSyncMerge.mediaKind(entry.mediaKind)
                let canonical = lease.canonicalMediaID
                    ?? MediaIdentity(pluginId: pluginID, itemId: entry.mediaKey, mediaKind: mediaKind).canonicalMediaId
                let media = MediaIdentity(pluginId: pluginID, canonicalMediaId: canonical, mediaKind: mediaKind)
                let title = try PluginSyncLocalState.item(media: media, in: db)?.title ?? entry.mediaKey
                series.append(PluginSyncUnknownOutcome(id: lease.token, title: title, waitingCount: lease.waitingCount))
            }
            series.sort { ($0.title ?? "").localizedStandardCompare($1.title ?? "") == .orderedAscending }
            return series + serverWide
        }
    }

    func resolveUnknown(expected: PluginOriginBinding, outcomeID: String,
                        resolution: PluginSyncUnknownResolution) async throws {
        try authority.checkBinding(expected)
        // The person checked the server. Nothing here claims the earlier request was undone.
        try await gate.resolveUnknownLease(pluginID: expected.pluginID, expectedScope: expected.scope,
                                           token: outcomeID, keepWaiting: resolution == .sendAgain)
        wake()
    }
}
