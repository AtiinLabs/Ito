import Foundation
import ito_runner
@testable import Ito

/// Shared by the sync screen view-model tests. The fakes keep the real rules the screens depend on: writes name the
/// current binding, a stale binding is rejected and the binding moves, and reads reflect what was written.

let syncTestPluginID = "plugin.suwayomi"
private let syncTestGeneration = UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!

func makeSyncTestBinding(revision: String? = "rev-1", scopeID: String = "scope-1") -> PluginOriginBinding {
    let base = PluginServerBase(scheme: "https", host: "manga.example", effectivePort: 443, path: "/server-a")
    return PluginOriginBinding(
        pluginID: syncTestPluginID,
        scope: PluginServerScope(serverScopeId: scopeID, serverIdentity: base.identity, accountGeneration: "acct-1", epoch: "epoch-1"),
        base: base,
        consentRevision: revision,
        declarationGeneration: syncTestGeneration
    )
}

struct SyncTestFailure: Error {}

final class FakeSyncAuthority: PluginSyncSettingsManaging, @unchecked Sendable {
    struct Write: Equatable {
        let expectedRevision: String?
        let outbound: PluginSyncOutboundTopics
        let inbound: PluginSyncInboundTopics
        let approved: Bool
    }

    var binding: PluginOriginBinding
    var outbound: PluginSyncOutboundTopics = []
    var inbound: PluginSyncInboundTopics = []
    var label: String? = "reader"
    var captureError: Error?
    var rejectNextWriteAsStale = false
    private(set) var writes: [Write] = []

    init(binding: PluginOriginBinding = makeSyncTestBinding()) {
        self.binding = binding
    }

    func captureBinding(pluginID: String, use: OriginUse) throws -> PluginOriginBinding {
        if let captureError { throw captureError }
        return binding
    }

    func effectiveTopics(pluginID: String, supportedOutbound: PluginSyncOutboundTopics,
                         supportedInbound: PluginSyncInboundTopics) throws -> PluginSyncConfiguration {
        PluginSyncConfiguration(pluginId: pluginID, outbound: outbound, inbound: inbound)
    }

    func accountLabel(pluginID: String) -> String? { label }

    /// Replaces the binding the way a consent change or account rotation would.
    func rotate(revision: String) {
        binding = makeSyncTestBinding(revision: revision)
    }

    func setTopicApproval(expected: PluginOriginBinding, outbound: PluginSyncOutboundTopics,
                          inbound: PluginSyncInboundTopics, approved: Bool, now: Date) async throws -> PluginOriginBinding {
        writes.append(Write(expectedRevision: expected.consentRevision, outbound: outbound, inbound: inbound, approved: approved))
        if rejectNextWriteAsStale {
            rejectNextWriteAsStale = false
            rotate(revision: "rev-2")
            throw PluginOriginError.staleBinding
        }
        guard expected.consentRevision == binding.consentRevision else { throw PluginOriginError.staleBinding }
        if approved {
            self.outbound.formUnion(outbound)
            self.inbound.formUnion(inbound)
        } else {
            self.outbound.subtract(outbound)
            self.inbound.subtract(inbound)
        }
        return binding
    }
}

final class FakeSyncStore: PluginSyncSettingsStoring, @unchecked Sendable {
    var pendingCount = 0
    var pausedCount = 0
    var resolveError: Error?
    private(set) var discardCalls: [String] = []
    private(set) var reauthorizeCalls: [String] = []

    func summaries() async throws -> [PluginSyncSummary] {
        [PluginSyncSummary(pluginID: syncTestPluginID, pendingCount: pendingCount, pausedCount: pausedCount,
                           blockedUnknownCount: 0, pauseReasons: [])]
    }

    func reauthorizePaused(pluginID: String, now: Date) async throws {
        reauthorizeCalls.append(pluginID)
        if let resolveError { throw resolveError }
        pausedCount = 0
    }

    func discardPaused(pluginID: String) async throws {
        discardCalls.append(pluginID)
        if let resolveError { throw resolveError }
        pausedCount = 0
    }
}

final class SyncRecorder: @unchecked Sendable {
    private(set) var calls: [String] = []
    var failure: Error?

    func record(_ pluginID: String) throws {
        calls.append(pluginID)
        if let failure { throw failure }
    }
}

final class FakeReviewServices: PluginSyncReviewServicing, @unchecked Sendable {
    var changes: [PluginSyncQueuedChange] = []
    var changesError: Error?
    var sendPreview = PluginSendLibraryPreview(addCount: 18, alreadyOnServerCount: 40, revision: "lib-1")
    var sendPreviewError: Error?
    var sendError: Error?
    private(set) var sendCalls: [PluginSendLibraryPreview] = []
    var matchResult: PluginMatchPreviewResult?
    var applyResult: PluginMatchApplyResult = .applied
    var applyError: Error?
    private(set) var applyCalls: [PluginMatchPreview] = []
    var remote: [PluginRemoteCategory] = []
    var remoteError: Error?
    var unknown: [PluginSyncUnknownOutcome] = []
    var unknownError: Error?
    var resolveError: Error?
    /// Rejects the next resolution the way a rotated binding would, leaving the outcome listed.
    var rejectNextResolveAsStale = false
    private(set) var resolveCalls: [ResolveCall] = []

    struct ResolveCall: Equatable {
        let consentRevision: String?
        let outcomeID: String
        let resolution: PluginSyncUnknownResolution
    }

    func queuedChanges(expected: PluginOriginBinding) async throws -> [PluginSyncQueuedChange] {
        if let changesError { throw changesError }
        return changes
    }

    func sendLibraryPreview(expected: PluginOriginBinding) async throws -> PluginSendLibraryPreview {
        if let sendPreviewError { throw sendPreviewError }
        return sendPreview
    }

    func sendLibrary(expected: PluginOriginBinding, preview: PluginSendLibraryPreview) async throws {
        sendCalls.append(preview)
        if let sendError { throw sendError }
    }

    func matchPreview(expected: PluginOriginBinding) async throws -> PluginMatchPreviewResult {
        guard let matchResult else { throw SyncTestFailure() }
        return matchResult
    }

    func applyMatch(expected: PluginOriginBinding, preview: PluginMatchPreview) async throws -> PluginMatchApplyResult {
        applyCalls.append(preview)
        if let applyError { throw applyError }
        return applyResult
    }

    func remoteCategories(expected: PluginOriginBinding) async throws -> [PluginRemoteCategory] {
        if let remoteError { throw remoteError }
        return remote
    }

    func unknownOutcomes(expected: PluginOriginBinding) async throws -> [PluginSyncUnknownOutcome] {
        if let unknownError { throw unknownError }
        return unknown
    }

    /// A successful resolution removes the outcome, like the real release does; a failed one leaves it listed.
    func resolveUnknown(expected: PluginOriginBinding, outcomeID: String, resolution: PluginSyncUnknownResolution) async throws {
        resolveCalls.append(ResolveCall(consentRevision: expected.consentRevision, outcomeID: outcomeID, resolution: resolution))
        if rejectNextResolveAsStale {
            rejectNextResolveAsStale = false
            throw PluginOriginError.staleBinding
        }
        if let resolveError { throw resolveError }
        guard unknown.contains(where: { $0.id == outcomeID }) else { throw PluginOriginError.staleBinding }
        unknown.removeAll { $0.id == outcomeID }
    }
}

final class FakeMappingStore: PluginCategoryMappingStoring, @unchecked Sendable {
    private(set) var bound: [PluginCategoryMapping] = []
    private(set) var restored: [PluginCategoryMapping] = []
    var writeError: Error?

    func seedRestored(remoteID: String, name: String, itoID: String) {
        restored.append(PluginCategoryMapping(pluginId: syncTestPluginID, serverScopeId: nil,
                                              remoteCategoryId: remoteID, remoteName: name, itoCategoryId: itoID))
    }

    func boundMappings(pluginId: String, serverScopeId: String) async throws -> [PluginCategoryMapping] {
        bound.filter { $0.serverScopeId == serverScopeId }
    }

    func restoredMappings(pluginId: String) async throws -> [PluginCategoryMapping] { restored }

    func setMapping(pluginId: String, serverScopeId: String, remoteCategoryId: String, remoteName: String,
                    itoCategoryId: String) async throws -> PluginCategoryMapping {
        if let writeError { throw writeError }
        let mapping = PluginCategoryMapping(pluginId: pluginId, serverScopeId: serverScopeId,
                                            remoteCategoryId: remoteCategoryId, remoteName: remoteName,
                                            itoCategoryId: itoCategoryId)
        bound.removeAll { $0.serverScopeId == serverScopeId && $0.remoteCategoryId == remoteCategoryId }
        bound.append(mapping)
        return mapping
    }

    func setMappingReplacingRestored(pluginId: String, serverScopeId: String, remoteCategoryId: String,
                                     remoteName: String, itoCategoryId: String) async throws -> PluginCategoryMapping {
        // One write: a failure leaves both lists as they were.
        let mapping = try await setMapping(pluginId: pluginId, serverScopeId: serverScopeId,
                                           remoteCategoryId: remoteCategoryId, remoteName: remoteName,
                                           itoCategoryId: itoCategoryId)
        restored.removeAll { $0.remoteCategoryId == remoteCategoryId }
        return mapping
    }

    func clearMapping(pluginId: String, serverScopeId: String, remoteCategoryId: String) async throws -> Bool {
        if let writeError { throw writeError }
        let before = bound.count
        bound.removeAll { $0.serverScopeId == serverScopeId && $0.remoteCategoryId == remoteCategoryId }
        return bound.count != before
    }

    func bindRestored(pluginId: String, remoteCategoryId: String, remoteName: String,
                      serverScopeId: String) async throws -> PluginCategoryMapping {
        if let writeError { throw writeError }
        guard let index = restored.firstIndex(where: { $0.remoteCategoryId == remoteCategoryId }) else {
            throw PluginCategoryMappingError.restoredMappingNotFound(remoteCategoryId: remoteCategoryId)
        }
        let mapping = PluginCategoryMapping(pluginId: pluginId, serverScopeId: serverScopeId,
                                            remoteCategoryId: remoteCategoryId, remoteName: remoteName,
                                            itoCategoryId: restored[index].itoCategoryId)
        restored.remove(at: index)
        bound.append(mapping)
        return mapping
    }

    func discardRestored(pluginId: String, remoteCategoryId: String) async throws -> Bool {
        if let writeError { throw writeError }
        let before = restored.count
        restored.removeAll { $0.remoteCategoryId == remoteCategoryId }
        return restored.count != before
    }
}

@MainActor
final class FakeLocalCategories: PluginLocalCategorizing {
    var categories: [LibraryCategory]
    private(set) var created: [String] = []

    init(names: [String] = []) {
        categories = names.enumerated().map { LibraryCategory(id: "ito-\($0.offset)", name: $0.element, sortOrder: $0.offset) }
    }

    func createCategory(name: String) async throws -> String {
        created.append(name)
        let id = "ito-new-\(created.count)"
        categories.append(LibraryCategory(id: id, name: name, sortOrder: categories.count))
        return id
    }
}
