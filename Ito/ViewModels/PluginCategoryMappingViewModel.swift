import Combine
import Foundation
import ito_runner

/// The mapping writes the screen makes. Every mapping is bound to the server scope of the binding the screen loaded.
nonisolated protocol PluginCategoryMappingStoring: Sendable {
    func boundMappings(pluginId: String, serverScopeId: String) async throws -> [PluginCategoryMapping]
    func restoredMappings(pluginId: String) async throws -> [PluginCategoryMapping]
    func setMapping(pluginId: String, serverScopeId: String, remoteCategoryId: String, remoteName: String,
                    itoCategoryId: String) async throws -> PluginCategoryMapping
    func setMappingReplacingRestored(pluginId: String, serverScopeId: String, remoteCategoryId: String,
                                     remoteName: String, itoCategoryId: String) async throws -> PluginCategoryMapping
    func clearMapping(pluginId: String, serverScopeId: String, remoteCategoryId: String) async throws -> Bool
    func bindRestored(pluginId: String, remoteCategoryId: String, remoteName: String,
                      serverScopeId: String) async throws -> PluginCategoryMapping
    func discardRestored(pluginId: String, remoteCategoryId: String) async throws -> Bool
}

extension PluginCategoryMappingStore: PluginCategoryMappingStoring {}

/// Ito's own categories: the choices a server category can map to, and creating one on request.
@MainActor
protocol PluginLocalCategorizing: AnyObject {
    var categories: [LibraryCategory] { get }
    func createCategory(name: String) async throws -> String
}

extension LibraryManager: PluginLocalCategorizing {}

struct PluginLocalCategoryChoice: Identifiable, Hashable {
    let id: String
    /// The user's category name. Data, not translated.
    let name: String
}

/// Maps a server's categories to Ito categories. Nothing is mapped or created until the user chooses it; the screen
/// only suggests an exact case-insensitive name match. Server category ids are opaque, so "0" is as valid as any other.
@MainActor
final class PluginCategoryMappingViewModel: ObservableObject {
    enum Failure: Equatable {
        case loadFailed
        case updateFailed
    }

    enum Phase: Equatable {
        case loading
        case ready
        case unavailable
        case failed(Failure)
    }

    struct Row: Identifiable, Equatable {
        enum State: Equatable {
            /// Bound to this server and used by sync.
            case mapped(PluginLocalCategoryChoice)
            case unmapped(suggestion: PluginLocalCategoryChoice?)
            /// Restored from a backup. Inert until the user confirms it against this server's current category.
            /// `onServer` is false when the server no longer lists that category id.
            case restored(PluginLocalCategoryChoice, onServer: Bool)
        }

        /// The server's opaque category id.
        let id: String
        /// The server's current name, or the restored name when the server no longer lists the category.
        let remoteName: String
        let state: State

        var canCreateLocalCategory: Bool { !remoteName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    @Published private(set) var phase: Phase = .loading
    @Published private(set) var rows: [Row] = []
    @Published private(set) var choices: [PluginLocalCategoryChoice] = []

    private let pluginID: String
    private let authority: PluginSyncSettingsManaging
    private let services: PluginSyncReviewServicing
    private let mappings: PluginCategoryMappingStoring
    private let localCategories: PluginLocalCategorizing
    private var binding: PluginOriginBinding?
    private var generation = 0
    private var isWriting = false

    init(pluginID: String, authority: PluginSyncSettingsManaging, services: PluginSyncReviewServicing,
         mappings: PluginCategoryMappingStoring, localCategories: PluginLocalCategorizing) {
        self.pluginID = pluginID
        self.authority = authority
        self.services = services
        self.mappings = mappings
        self.localCategories = localCategories
    }

    func currentRow(id: String) -> Row? { rows.first { $0.id == id } }

    func load() async {
        generation += 1
        phase = .loading
        await refresh(token: generation, outcome: nil)
    }

    func choose(_ choice: PluginLocalCategoryChoice, for remoteID: String) async {
        await write(for: remoteID) { binding, row in
            // An explicit choice replaces any inert restored mapping for this server category, in the same write.
            _ = try await self.mappings.setMappingReplacingRestored(
                pluginId: self.pluginID, serverScopeId: binding.scope.serverScopeId,
                remoteCategoryId: row.id, remoteName: row.remoteName, itoCategoryId: choice.id)
        }
    }

    /// Creates an Ito category named after the server's category, then maps to it. Only on the user's tap.
    func createAndMap(remoteID: String) async {
        await write(for: remoteID) { binding, row in
            guard row.canCreateLocalCategory else { throw PluginCategoryMappingError.emptyRemoteCategoryId }
            let itoID = try await self.localCategories.createCategory(name: row.remoteName)
            _ = try await self.mappings.setMapping(pluginId: self.pluginID, serverScopeId: binding.scope.serverScopeId,
                                                   remoteCategoryId: row.id, remoteName: row.remoteName,
                                                   itoCategoryId: itoID)
        }
    }

    /// Removes the server category's mapping, whether bound or restored.
    func dontSync(remoteID: String) async {
        await write(for: remoteID) { binding, row in
            switch row.state {
            case .mapped:
                _ = try await self.mappings.clearMapping(pluginId: self.pluginID,
                                                         serverScopeId: binding.scope.serverScopeId,
                                                         remoteCategoryId: row.id)
            case .restored:
                _ = try await self.mappings.discardRestored(pluginId: self.pluginID, remoteCategoryId: row.id)
            case .unmapped:
                break
            }
        }
    }

    /// Binds a restored mapping to this server after the user confirmed it against the server's current category.
    func confirmRestored(remoteID: String) async {
        await write(for: remoteID) { binding, row in
            guard case .restored(_, onServer: true) = row.state else { return }
            _ = try await self.mappings.bindRestored(pluginId: self.pluginID, remoteCategoryId: row.id,
                                                     remoteName: row.remoteName,
                                                     serverScopeId: binding.scope.serverScopeId)
        }
    }

    private func write(for remoteID: String, _ work: (PluginOriginBinding, Row) async throws -> Void) async {
        guard !isWriting, let loaded = binding, let row = currentRow(id: remoteID) else { return }
        isWriting = true
        defer { isWriting = false }
        generation += 1
        let token = generation
        var outcome: Failure?
        do {
            // The screen's binding must still be the current one before anything is written under its scope.
            guard (try? authority.captureBinding(pluginID: pluginID, use: .sync)) == loaded else {
                throw PluginOriginError.staleBinding
            }
            try await work(loaded, row)
        } catch {
            outcome = .updateFailed
        }
        await refresh(token: token, outcome: outcome)
    }

    /// Re-reads server categories and stored mappings, even after a failed write, so rows never show a choice
    /// that was not stored. An unreadable server list is an error, never an empty list.
    private func refresh(token: Int, outcome: Failure?) async {
        let captured: PluginOriginBinding
        do {
            captured = try authority.captureBinding(pluginID: pluginID, use: .sync)
        } catch {
            guard token == generation else { return }
            binding = nil
            rows = []
            phase = .unavailable
            return
        }
        let loaded: (remote: [PluginRemoteCategory], bound: [PluginCategoryMapping], restored: [PluginCategoryMapping])?
        do {
            let remote = try await services.remoteCategories(expected: captured)
            let bound = try await mappings.boundMappings(pluginId: pluginID, serverScopeId: captured.scope.serverScopeId)
            let restored = try await mappings.restoredMappings(pluginId: pluginID)
            loaded = (remote, bound, restored)
        } catch {
            loaded = nil
        }
        guard token == generation else { return }
        binding = captured
        guard let loaded else {
            rows = []
            phase = .failed(.loadFailed)
            return
        }
        let available = localCategories.categories.filter { !$0.isSystemCategory }
            .map { PluginLocalCategoryChoice(id: $0.id, name: $0.name) }
        choices = available
        rows = Self.makeRows(remote: loaded.remote, bound: loaded.bound, restored: loaded.restored, choices: available)
        phase = outcome.map { Phase.failed($0) } ?? .ready
    }

    private static func makeRows(
        remote: [PluginRemoteCategory], bound: [PluginCategoryMapping], restored: [PluginCategoryMapping],
        choices: [PluginLocalCategoryChoice]
    ) -> [Row] {
        func choice(_ id: String) -> PluginLocalCategoryChoice {
            choices.first { $0.id == id } ?? PluginLocalCategoryChoice(
                id: id, name: String(localized: "Ito category", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Stand-in name for a mapped Ito category whose name isn't loaded yet"))
        }
        let boundByRemote = Dictionary(bound.map { ($0.remoteCategoryId, $0) }, uniquingKeysWith: { first, _ in first })
        let restoredByRemote = Dictionary(restored.map { ($0.remoteCategoryId, $0) }, uniquingKeysWith: { first, _ in first })
        var rows: [Row] = remote.map { category in
            if let mapping = boundByRemote[category.id] {
                return Row(id: category.id, remoteName: category.name, state: .mapped(choice(mapping.itoCategoryId)))
            }
            if let mapping = restoredByRemote[category.id] {
                return Row(id: category.id, remoteName: category.name,
                           state: .restored(choice(mapping.itoCategoryId), onServer: true))
            }
            let trimmed = category.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let suggestion = choices.first { $0.name.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(trimmed) == .orderedSame }
            return Row(id: category.id, remoteName: category.name, state: .unmapped(suggestion: suggestion))
        }
        let listed = Set(remote.map(\.id))
        for mapping in restored where !listed.contains(mapping.remoteCategoryId) && boundByRemote[mapping.remoteCategoryId] == nil {
            rows.append(Row(id: mapping.remoteCategoryId, remoteName: mapping.remoteName,
                            state: .restored(choice(mapping.itoCategoryId), onServer: false)))
        }
        return rows
    }
}
