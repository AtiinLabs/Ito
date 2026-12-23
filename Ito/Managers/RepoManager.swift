import OSLog
import Foundation
import Combine
import CryptoKit
import GRDB
import ito_runner

/// One version of a package an index serves. An index lists every version it serves under a package's `versions`,
/// newest first, so an Ito that can't run the newest one is offered the newest it can.
nonisolated public struct RepoPackageVersion: Codable, Hashable, Sendable {
    public let version: String
    public let minAppVersion: String
    public let downloadUrl: String
    public let sha256: String
    public let abi: Int?
    public let sdk: String?
    public let imports: [String]?
    public let kinds: [String]?
    public let features: [String]?

    enum CodingKeys: String, CodingKey {
        case version, minAppVersion = "min_app_version"
        case downloadUrl = "download_url"
        case sha256, abi, sdk, imports, kinds, features
    }

    init(
        version: String, minAppVersion: String, downloadUrl: String, sha256: String,
        abi: Int? = nil, sdk: String? = nil, imports: [String]? = nil,
        kinds: [String]? = nil, features: [String]? = nil
    ) {
        self.version = version
        self.minAppVersion = minAppVersion
        self.downloadUrl = downloadUrl
        self.sha256 = sha256
        self.abi = abi
        self.sdk = sdk
        self.imports = imports
        self.kinds = kinds
        self.features = features
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.version = try container.decode(String.self, forKey: .version)
        self.minAppVersion = try container.decode(String.self, forKey: .minAppVersion)
        self.downloadUrl = try container.decode(String.self, forKey: .downloadUrl)
        self.sha256 = try container.decode(String.self, forKey: .sha256)
        // A malformed ABI or import list would make an unrunnable version look runnable, so the element is skipped.
        self.abi = try container.decodeIfPresent(Int.self, forKey: .abi)
        self.sdk = try container.decodeIfPresent(String.self, forKey: .sdk)
        self.imports = try container.decodeIfPresent([String].self, forKey: .imports)
        self.kinds = try? container.decodeIfPresent([String].self, forKey: .kinds)
        self.features = try? container.decodeIfPresent([String].self, forKey: .features)
    }

    /// Why this version can't run in an Ito at `currentAppVersion` reading `supported` ABIs, or nil when it can.
    nonisolated func compatibilityRefusal(currentAppVersion: String, supported: ClosedRange<Int>) -> PluginIncompatibility? {
        PluginIncompatibility.appVersion(required: minAppVersion, current: currentAppVersion)
            ?? PluginIncompatibility.declared(abi: abi, imports: imports, supported: supported)
    }
}

/// Decodes to nil instead of throwing, so one malformed element doesn't discard its neighbours.
nonisolated private struct LossyElement<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) {
        value = try? Value(from: decoder)
    }
}

nonisolated public struct RepoPackage: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let version: String
    public let minAppVersion: String
    public let downloadUrl: String
    public let iconUrl: String?
    public let sha256: String
    public let pluginType: String
    public let archived: Bool?
    public let archivedReason: String?
    public let archivedDate: String?
    /// The ABI the plugin was built for, as its packager recorded it. Absent in older indexes.
    public let abi: Int?
    /// The SDK the plugin was built with, such as "ito-rs 0.1.1". Absent in older indexes.
    public let sdk: String?
    /// The host functions the plugin imports, as "module.name". Absent in older indexes.
    public let imports: [String]?
    /// Optional hints for the media kinds served by this package. Absent in older indexes.
    public let kinds: [String]?
    /// Pre-download hints only. Installed binary features, never manifest hints, authorize calls.
    public let features: [String]?
    /// A one-line description of the plugin as its index publishes it, shown as written. Absent in older indexes.
    public let summary: String?
    /// Every version the index serves, newest first, including the one in the fields above. Absent when the index
    /// serves one version, and in indexes that predate it.
    public let versions: [RepoPackageVersion]?
    /// The newest version the index lists when this Ito can't run it and the fields above describe an older one.
    /// Set only by `resolved`; never stored and never read from an index.
    public let newerVersion: String?
    /// The Ito that `newerVersion` needs, or nil when it names none (it needs something else this Ito lacks).
    public let newerMinAppVersion: String?

    public var supportedKinds: [MediaKind] {
        if let kinds {
            var seen = Set<MediaKind>()
            var result: [MediaKind] = []
            for raw in kinds {
                if let kind = MediaKind(rawValue: raw.lowercased()), seen.insert(kind).inserted {
                    result.append(kind)
                }
            }
            if !result.isEmpty {
                return result
            }
        }
        if let fallback = MediaKind(rawValue: pluginType.lowercased()) {
            return [fallback]
        }
        return []
    }

    enum CodingKeys: String, CodingKey {
        case id, name, version, minAppVersion = "min_app_version"
        case downloadUrl = "download_url"
        case iconUrl = "icon_url"
        case sha256
        case pluginType = "type"
        case archived
        case archivedReason = "archived_reason"
        case archivedDate = "archived_date"
        case abi, sdk, imports, kinds, features, summary, versions
    }

    public init(
        id: String, name: String, version: String, minAppVersion: String, downloadUrl: String,
        iconUrl: String?, sha256: String, pluginType: String, archived: Bool?,
        archivedReason: String?, archivedDate: String?,
        abi: Int? = nil, sdk: String? = nil, imports: [String]? = nil,
        kinds: [String]? = nil,
        features: [String]? = nil,
        summary: String? = nil,
        versions: [RepoPackageVersion]? = nil,
        newerVersion: String? = nil,
        newerMinAppVersion: String? = nil
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.minAppVersion = minAppVersion
        self.downloadUrl = downloadUrl
        self.iconUrl = iconUrl
        self.sha256 = sha256
        self.pluginType = pluginType
        self.archived = archived
        self.archivedReason = archivedReason
        self.archivedDate = archivedDate
        self.abi = abi
        self.sdk = sdk
        self.imports = imports
        self.kinds = kinds
        self.features = features
        self.summary = Self.normalizedSummary(summary)
        self.versions = versions
        self.newerVersion = newerVersion
        self.newerMinAppVersion = newerMinAppVersion
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        self.version = try container.decode(String.self, forKey: .version)
        self.minAppVersion = try container.decode(String.self, forKey: .minAppVersion)
        self.downloadUrl = try container.decode(String.self, forKey: .downloadUrl)
        self.iconUrl = try container.decodeIfPresent(String.self, forKey: .iconUrl)
        self.sha256 = try container.decode(String.self, forKey: .sha256)
        self.pluginType = try container.decode(String.self, forKey: .pluginType)
        self.archived = try container.decodeIfPresent(Bool.self, forKey: .archived)
        self.archivedReason = try container.decodeIfPresent(String.self, forKey: .archivedReason)
        self.archivedDate = try container.decodeIfPresent(String.self, forKey: .archivedDate)
        self.abi = try container.decodeIfPresent(Int.self, forKey: .abi)
        self.sdk = try container.decodeIfPresent(String.self, forKey: .sdk)
        self.imports = try container.decodeIfPresent([String].self, forKey: .imports)
        self.kinds = try? container.decodeIfPresent([String].self, forKey: .kinds)
        self.features = try? container.decodeIfPresent([String].self, forKey: .features)
        // A malformed summary must not make the whole index undecodable, like `kinds` and `features`.
        self.summary = Self.normalizedSummary(try? container.decodeIfPresent(String.self, forKey: .summary))
        // Malformed `versions` must not make the index undecodable either; a malformed element is skipped.
        let listed = (try? container.decodeIfPresent([LossyElement<RepoPackageVersion>].self, forKey: .versions))?
            .compactMap { $0.value }
        self.versions = listed?.isEmpty == false ? listed : nil
        self.newerVersion = nil
        self.newerMinAppVersion = nil
    }
}

extension RepoPackage {
    nonisolated public var isArchived: Bool { archived ?? false }

    /// A summary as it is shown: trimmed, and absent when nothing is left.
    fileprivate nonisolated static func normalizedSummary(_ summary: String?) -> String? {
        guard let trimmed = summary?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// Why this package can't run in an Ito at `currentAppVersion` reading `supported` ABIs, or nil when it can.
    /// The index entry's ABI and imports are all a package not yet downloaded can be judged by.
    nonisolated func compatibilityRefusal(
        currentAppVersion: String = AppVersion.marketing,
        supported: ClosedRange<Int> = ItoRunner.supportedABIVersions
    ) -> PluginIncompatibility? {
        listedVersion.compatibilityRefusal(currentAppVersion: currentAppVersion, supported: supported)
    }

    /// The version the top-level fields describe.
    private nonisolated var listedVersion: RepoPackageVersion {
        RepoPackageVersion(
            version: version, minAppVersion: minAppVersion, downloadUrl: downloadUrl, sha256: sha256,
            abi: abi, sdk: sdk, imports: imports, kinds: kinds, features: features
        )
    }

    /// This package as the version this Ito should be served. The candidates are the top-level version and
    /// `versions`, one per version number. The newest one this Ito can run wins; when none can, the newest overall
    /// does, so its refusal shows as it always has. Package-level fields are unchanged. When a newer version exists
    /// that needs a newer Ito, it is named in `newerVersion` and `newerMinAppVersion`.
    nonisolated func resolved(currentAppVersion: String, supported: ClosedRange<Int>) -> RepoPackage {
        guard let versions, !versions.isEmpty else { return self }
        var candidates = [listedVersion]
        for candidate in versions where !candidates.contains(where: { $0.version == candidate.version }) {
            candidates.append(candidate)
        }
        let ordered = candidates.enumerated().sorted { lhs, rhs in
            let order = lhs.element.version.compare(rhs.element.version, options: .numeric)
            return order == .orderedSame ? lhs.offset < rhs.offset : order == .orderedDescending
        }.map { $0.element }
        let newest = ordered[0]
        let chosen = ordered.first {
            $0.compatibilityRefusal(currentAppVersion: currentAppVersion, supported: supported) == nil
        } ?? newest

        var newerVersion: String?
        var newerMinAppVersion: String?
        if chosen.version != newest.version,
           case .requiresNewerApp(let minimum)? = newest.compatibilityRefusal(
               currentAppVersion: currentAppVersion, supported: supported
           ) {
            newerVersion = newest.version
            newerMinAppVersion = minimum
        }
        return RepoPackage(
            id: id, name: name, version: chosen.version, minAppVersion: chosen.minAppVersion,
            downloadUrl: chosen.downloadUrl, iconUrl: iconUrl, sha256: chosen.sha256, pluginType: pluginType,
            archived: archived, archivedReason: archivedReason, archivedDate: archivedDate,
            abi: chosen.abi, sdk: chosen.sdk, imports: chosen.imports, kinds: chosen.kinds,
            features: chosen.features, summary: summary, versions: versions,
            newerVersion: newerVersion, newerMinAppVersion: newerMinAppVersion
        )
    }
}

nonisolated public struct RepoIndex: Codable, Equatable, Sendable {
    public let repoName: String
    public let repoUrl: String
    public let description: String
    public let packages: [RepoPackage]

    enum CodingKeys: String, CodingKey {
        case repoName = "repo_name"
        case repoUrl = "repo_url"
        case description, packages
    }

    /// This index with every package resolved to the version `currentAppVersion` and `supported` can run.
    nonisolated func resolved(currentAppVersion: String, supported: ClosedRange<Int>) -> RepoIndex {
        RepoIndex(
            repoName: repoName,
            repoUrl: repoUrl,
            description: description,
            packages: packages.map { $0.resolved(currentAppVersion: currentAppVersion, supported: supported) }
        )
    }
}

nonisolated public struct Repository: Codable, Identifiable, Equatable, Sendable {
    public var id: String { url }
    public let url: String
    public var lastFetched: Date?
    public var index: RepoIndex?
}

public enum RepositoryAdditionResult: Equatable {
    case added
    case alreadyPresent
}

public struct RepositoryRefreshFailure: LocalizedError, Equatable, Sendable {
    public struct Item: Equatable, Sendable {
        public let repositoryURL: String
        public let reason: String
    }

    public let items: [Item]

    public var errorDescription: String? {
        guard !items.isEmpty else { return nil }
        if items.count == 1 {
            return String(localized: "Failed to refresh \(items[0].repositoryURL): \(items[0].reason)", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        }
        return String(localized: "Failed to refresh \(items.count) repositories.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
    }
}

public enum RepositoryPackageInstallationError: LocalizedError {
    case invalidPackageIdentifier
    case packageUnavailable
    case archived
    case rollbackFailed

    public var errorDescription: String? {
        switch self {
        case .invalidPackageIdentifier:
            return String(localized: "The repository package identifier is invalid.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .packageUnavailable:
            return String(localized: "The package is no longer available from the repository.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .archived:
            return String(localized: "Archived plugins cannot be installed or updated.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .rollbackFailed:
            return String(localized: "The package installation failed and the previous plugin could not be restored.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        }
    }
}

private actor RepositoryMutationGate {
    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        guard isLocked else {
            isLocked = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        guard !waiters.isEmpty else {
            isLocked = false
            return
        }
        waiters.removeFirst().resume()
    }
}

private struct PackageInstallationRequest: Equatable {
    let repositoryURL: String
    let version: String
    let downloadURL: String
    let sha256: String
}

@MainActor
public class RepoManager: ObservableObject {
    @Published public private(set) var repositories: [Repository] = []
    private let dbPool: DatabasePool
    private let pluginStatePublisher: (any RepositoryPluginStatePublishing)?
    private let indexFetcher: @Sendable (URL) async throws -> Data
    private let packageFetcher: @Sendable (URLRequest) async throws -> Data
    private let configuredPluginsDirectory: URL?
    private let repositoryMutationGate = RepositoryMutationGate()
    /// Where the app-owned fetchers read the live network policy from. Empty until composition provides it.
    private let policy: AppNetworkAuthorityProvider
    /// The plugin directory gate of the owning `PluginManager`, or a private one when there is none.
    private let directoryGate: PluginDirectoryGate
    /// Where a downloaded package is copied to be checked. The system temporary directory unless a caller points it
    /// elsewhere, as tests do to make it unwritable.
    private let scratchDirectory: URL
    /// The ABI range package and install checks accept: `ItoRunner.supportedABIVersions` in production.
    private let supportedABI: ClosedRange<Int>
    private var activeRefresh: (id: UUID, task: Task<Void, Error>)?
    private var activePackageInstallations: [
        String: (id: UUID, request: PackageInstallationRequest, task: Task<Void, Error>)
    ] = [:]

    /// The running app's version, compared with each package's `min_app_version`.
    public let currentAppVersion: String

    /// The AtiinLabs plugin repository (first-party reading-service plugins), in normalized form.
    /// New databases start with it; see FirstRunSetupBootstrapExtension.
    public nonisolated static let defaultRepositoryURL = "https://atiinlabs.github.io/sources"

    public convenience init(
        dbPool: DatabasePool,
        pluginManager: PluginManager? = nil,
        indexFetcher: (@Sendable (URL) async throws -> Data)? = nil
    ) {
        self.init(
            dbPool: dbPool,
            pluginManager: pluginManager,
            pluginsDirectory: pluginManager?.configuredInstalledPluginsDirectory,
            packageFetcher: nil,
            indexFetcher: indexFetcher
        )
    }

    public convenience init(
        dbPool: DatabasePool,
        pluginManager: PluginManager? = nil,
        pluginsDirectory: URL?,
        packageFetcher: (@Sendable (URLRequest) async throws -> Data)? = nil,
        indexFetcher: (@Sendable (URL) async throws -> Data)? = nil,
        scratchDirectory: URL? = nil,
        supportedABI: ClosedRange<Int>? = nil,
        currentAppVersion: String? = nil
    ) {
        self.init(
            dbPool: dbPool,
            pluginManager: pluginManager,
            pluginsDirectory: pluginsDirectory,
            packageFetcher: packageFetcher,
            indexFetcher: indexFetcher,
            scratchDirectory: scratchDirectory,
            supportedABI: supportedABI,
            currentAppVersion: currentAppVersion,
            pluginStatePublisher: nil
        )
    }

    /// `pluginStatePublisher` stands in for the plugin manager's publish step after an install; the manager is it
    /// when none is given. Tests use it to observe what an install does once its file is written.
    init(
        dbPool: DatabasePool,
        pluginManager: PluginManager? = nil,
        pluginsDirectory: URL?,
        packageFetcher: (@Sendable (URLRequest) async throws -> Data)? = nil,
        indexFetcher: (@Sendable (URL) async throws -> Data)? = nil,
        scratchDirectory: URL? = nil,
        supportedABI: ClosedRange<Int>? = nil,
        currentAppVersion: String? = nil,
        pluginStatePublisher: (any RepositoryPluginStatePublishing)?
    ) {
        let policy = AppNetworkAuthorityProvider()
        self.policy = policy
        self.dbPool = dbPool
        self.pluginStatePublisher = pluginStatePublisher ?? pluginManager
        self.directoryGate = pluginManager?.directoryGate ?? PluginDirectoryGate()
        self.scratchDirectory = scratchDirectory ?? FileManager.default.temporaryDirectory
        // The same range the plugin manager judges installed files by, so a feed and its installed file never disagree.
        self.supportedABI = supportedABI ?? pluginManager?.supportedABI ?? ItoRunner.supportedABIVersions
        self.currentAppVersion = currentAppVersion ?? AppVersion.marketing
        self.configuredPluginsDirectory = pluginsDirectory ?? pluginManager?.configuredInstalledPluginsDirectory
        if let packageFetcher {
            self.packageFetcher = packageFetcher
        } else {
            self.packageFetcher = { request in
                let transport = PolicyHTTPTransport(session: .shared, authority: policy.authority(purpose: .manualCatalogRefresh))
                let (data, response) = try await transport.data(for: request)
                if let response = response as? HTTPURLResponse,
                   !(200...299).contains(response.statusCode) {
                    if response.statusCode == 404 || response.statusCode == 410 {
                        throw RepositoryPackageInstallationError.packageUnavailable
                    }
                    throw URLError(.fileDoesNotExist)
                }
                return data
            }
        }
        if let indexFetcher {
            self.indexFetcher = indexFetcher
        } else {
            #if DEBUG
            if UITestLaunchConfiguration.current.repositoryDeepLinkEnabled
                || UITestLaunchConfiguration.current.onboardingEnabled {
                self.indexFetcher = { url in
                    try UITestLaunchConfiguration.repositoryIndexData(for: url)
                }
                return
            }
            #endif
            self.indexFetcher = { url in
                // Skip the local HTTP cache. GitHub Pages sends max-age=600, so a cached
                // index hid newly published versions for up to ten minutes after refresh.
                let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
                let transport = PolicyHTTPTransport(session: .shared, authority: policy.authority(purpose: .manualCatalogRefresh))
                let (data, response) = try await transport.data(for: request)
                if let response = response as? HTTPURLResponse,
                   !(200...299).contains(response.statusCode) {
                    throw URLError(URLError.Code(rawValue: response.statusCode))
                }
                return data
            }
        }
    }

    /// Gives repository fetches the live network policy. Index refreshes and package downloads are explicit user
    /// actions, so the policy only refuses them when no usable path exists.
    func configure(networkContexts: PluginNetworkContexts) {
        policy.set(networkContexts)
    }

    public func reload() async throws {
        try await withRepositoryMutation {
            let appVersion = currentAppVersion
            let abi = supportedABI
            repositories = try await dbPool.read { db in
                try RepositoryRecord.order(Column("url")).fetchAll(db).map { record in
                    Repository(
                        url: record.url,
                        lastFetched: record.lastFetched,
                        index: Self.storedIndex(record)?.resolved(currentAppVersion: appVersion, supported: abi)
                    )
                }
            }
        }
    }

    /// The repository's stored index. One that can't be read is dropped, so that repository
    /// shows no packages until it is refreshed, and the other repositories still load.
    nonisolated private static func storedIndex(_ record: RepositoryRecord) -> RepoIndex? {
        guard let payload = record.indexPayload else { return nil }
        guard let index = try? JSONDecoder().decode(RepoIndex.self, from: payload) else {
            AppLogger.plugin.error("RepoManager: a stored repository index couldn't be read; refresh to replace it")
            return nil
        }
        return index
    }

    private func normalizedURL(_ rawURL: String) throws -> String {
        guard var components = URLComponents(string: rawURL) else {
            throw URLError(.badURL)
        }
        if components.path.hasSuffix("/index.json") {
            components.path.removeLast("/index.json".count)
        }
        while components.path.count > 1 && components.path.hasSuffix("/") {
            components.path.removeLast()
        }
        guard let normalized = components.url?.absoluteString else {
            throw URLError(.badURL)
        }
        return normalized
    }

    @discardableResult
    public func addRepository(url: String) async throws -> RepositoryAdditionResult {
        let normalizedUrl = try normalizedURL(url)

        return try await withRepositoryMutation {
            guard !repositories.contains(where: { $0.url == normalizedUrl }) else {
                return .alreadyPresent
            }

            do {
                try await fetchAndStoreNewRepository(normalizedUrl, replacingStoredRow: false)
                return .added
            } catch {
                AppLogger.database.error(
                    "Repository add failed; category=\(Self.logCategory(error), privacy: .public)"
                )
                throw error
            }
        }
    }

    /// Fetches the index of a repository this manager doesn't hold, stores it and lists it. With
    /// `replacingStoredRow` a row the manager hasn't loaded yet is overwritten instead of conflicting. Requires the
    /// mutation gate.
    @discardableResult
    private func fetchAndStoreNewRepository(_ url: String, replacingStoredRow: Bool) async throws -> RepoIndex {
        var repo = Repository(url: url)
        let fetchedIndex = try await fetchIndex(for: url)
        try Task.checkCancellation()
        let resolvedIndex = resolved(fetchedIndex)
        repo.index = resolvedIndex
        repo.lastFetched = Date()

        let record = RepositoryRecord(
            url: repo.url,
            lastFetched: repo.lastFetched,
            indexPayload: try JSONEncoder().encode(fetchedIndex)
        )
        try await dbPool.write { db in
            if replacingStoredRow {
                try record.save(db)
            } else {
                try record.insert(db)
            }
        }
        repositories.append(repo)
        repositories.sort { $0.url < $1.url }
        return resolvedIndex
    }

    public func removeRepository(url: String) async throws {
        let normalized = try normalizedURL(url)
        try await withRepositoryMutation {
            _ = try await dbPool.write { db in
                try RepositoryRecord.deleteOne(db, key: normalized)
            }
            repositories.removeAll { $0.url == normalized }
        }
    }

    public func refreshAll() async {
        try? await refreshAllReportingFailures()
    }

    public func refreshAllReportingFailures() async throws {
        if let activeRefresh {
            try await activeRefresh.task.value
            return
        }

        let operationID = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            try await self.performRefreshAll()
        }
        activeRefresh = (operationID, task)
        defer {
            if activeRefresh?.id == operationID {
                activeRefresh = nil
            }
        }
        try await task.value
    }

    private func performRefreshAll() async throws {
        try await withRepositoryMutation {
            try await performLockedRefreshAll()
        }
    }

    private func performLockedRefreshAll() async throws {
        let repositoriesToRefresh = repositories
        var failures: [RepositoryRefreshFailure.Item] = []

        for repo in repositoriesToRefresh {
            do {
                try await storeFreshIndex(for: repo.url)
            } catch {
                AppLogger.database.error(
                    "Repository refresh failed; category=\(Self.logCategory(error), privacy: .public)"
                )
                failures.append(
                    RepositoryRefreshFailure.Item(
                        repositoryURL: repo.url,
                        reason: error.localizedDescription
                    )
                )
            }
        }

        if !failures.isEmpty {
            throw RepositoryRefreshFailure(items: failures)
        }
    }

    /// Fetches and persists the current index of a repository. Requires the mutation gate.
    @discardableResult
    private func storeFreshIndex(for repositoryURL: String) async throws -> RepoIndex {
        let newIndex = try await fetchIndex(for: repositoryURL)
        let fetchedAt = Date()
        let record = RepositoryRecord(
            url: repositoryURL,
            lastFetched: fetchedAt,
            indexPayload: try JSONEncoder().encode(newIndex)
        )
        try await dbPool.write { db in try record.save(db) }
        let resolvedIndex = resolved(newIndex)
        if let index = repositories.firstIndex(where: { $0.url == repositoryURL }) {
            repositories[index].index = resolvedIndex
            repositories[index].lastFetched = fetchedAt
        }
        return resolvedIndex
    }

    /// `index` as this app serves it: every package at the newest version this Ito can run. The stored index is never
    /// resolved, so a later app version can resolve it differently.
    private func resolved(_ index: RepoIndex) -> RepoIndex {
        index.resolved(currentAppVersion: currentAppVersion, supported: supportedABI)
    }

    private func fetchIndex(for urlStr: String) async throws -> RepoIndex {
        guard let url = URL(string: urlStr) else {
            throw URLError(.badURL)
        }
        let indexUrl = url.lastPathComponent == "index.json" ? url : url.appendingPathComponent("index.json")

        let data = try await indexFetcher(indexUrl)

        return try JSONDecoder().decode(RepoIndex.self, from: data)
    }

    /// A fixed description of why a repository operation failed. Repository URLs,
    /// names and response content never reach the log.
    private static func logCategory(_ error: any Error) -> String {
        switch error {
        case is CancellationError:
            return "cancelled"
        case let error as URLError:
            return "network(\(error.code.rawValue))"
        case is DecodingError:
            return "decoding"
        case is DatabaseError:
            return "database"
        default:
            return "other"
        }
    }

    /// The repository's current index, fetched from the network. A repository this manager doesn't hold yet is added
    /// first; one it holds has its stored index replaced. Unlike `refreshAllReportingFailures`, the underlying error
    /// reaches the caller, so it can tell an offline device from an unreadable index.
    func loadIndex(forRepository url: String) async throws -> RepoIndex {
        let normalizedUrl = try normalizedURL(url)
        return try await withRepositoryMutation {
            do {
                if repositories.contains(where: { $0.url == normalizedUrl }) {
                    return try await storeFreshIndex(for: normalizedUrl)
                }
                return try await fetchAndStoreNewRepository(normalizedUrl, replacingStoredRow: true)
            } catch {
                AppLogger.database.error(
                    "Repository index load failed; category=\(Self.logCategory(error), privacy: .public)"
                )
                throw error
            }
        }
    }

    /// Stops the install of `packageID` that is running, if any. An install that already wrote its file can't be
    /// stopped and still ends installed; one stopped earlier throws `CancellationError` having changed nothing. A
    /// later `installPackage` for the same package starts a new install.
    func cancelPackageInstallation(packageID: String) {
        activePackageInstallations[packageID]?.task.cancel()
    }

    /// Why `package` can't run in this app, or nil when it can.
    func compatibilityRefusal(for package: RepoPackage) -> PluginIncompatibility? {
        package.compatibilityRefusal(currentAppVersion: currentAppVersion, supported: supportedABI)
    }

    public func installPackage(_ pkg: RepoPackage, repositoryUrl: String) async throws {
        try requireActivePackage(pkg, repositoryURL: repositoryUrl)
        if let refusal = compatibilityRefusal(for: pkg) {
            throw refusal
        }
        let request = PackageInstallationRequest(
            repositoryURL: repositoryUrl,
            version: pkg.version,
            downloadURL: pkg.downloadUrl,
            sha256: pkg.sha256
        )
        if let activeInstallation = activePackageInstallations[pkg.id] {
            if activeInstallation.request == request, !activeInstallation.task.isCancelled {
                try await activeInstallation.task.value
                return
            }
            _ = try? await activeInstallation.task.value
            if activePackageInstallations[pkg.id]?.id == activeInstallation.id {
                activePackageInstallations[pkg.id] = nil
            }
            try await installPackage(pkg, repositoryUrl: repositoryUrl)
            return
        }

        let operationID = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            try await self.performInstallPackage(pkg, repositoryUrl: repositoryUrl)
        }
        activePackageInstallations[pkg.id] = (operationID, request, task)
        defer {
            if activePackageInstallations[pkg.id]?.id == operationID {
                activePackageInstallations[pkg.id] = nil
            }
        }
        try await task.value
    }

    private func performInstallPackage(_ pkg: RepoPackage, repositoryUrl: String) async throws {
        do {
            try await downloadAndInstall(pkg, repositoryUrl: repositoryUrl)
        } catch RepositoryPackageInstallationError.packageUnavailable {
            // Publishing a new version removes the old package file, so a stored index
            // can name a download that is gone. Install what the repository lists now.
            guard let current = try await currentPackage(id: pkg.id, repositoryUrl: repositoryUrl),
                  current.downloadUrl != pkg.downloadUrl || current.sha256 != pkg.sha256,
                  compatibilityRefusal(for: current) == nil else {
                throw RepositoryPackageInstallationError.packageUnavailable
            }
            try await downloadAndInstall(current, repositoryUrl: repositoryUrl)
        }
    }

    private func currentPackage(id: String, repositoryUrl: String) async throws -> RepoPackage? {
        try await withRepositoryMutation {
            guard repositories.contains(where: { $0.url == repositoryUrl }) else { return nil }
            return try await storeFreshIndex(for: repositoryUrl).packages.first { $0.id == id }
        }
    }

    private func requireActivePackage(_ package: RepoPackage, repositoryURL: String) throws {
        let listed = repositories.first { $0.url == repositoryURL }?.index?.packages.first { $0.id == package.id }
        guard !package.isArchived, listed?.isArchived != true else {
            throw RepositoryPackageInstallationError.archived
        }
    }

    private func downloadAndInstall(_ pkg: RepoPackage, repositoryUrl: String) async throws {
        // Re-check replacements resolved from a refreshed index as well as the original request.
        try requireActivePackage(pkg, repositoryURL: repositoryUrl)
        let pluginsDirectory = try resolvedPluginsDirectory()
        let destUrl = try packageDestinationURL(
            packageID: pkg.id,
            pluginsDirectory: pluginsDirectory
        )
        guard let url = URL(string: "\(repositoryUrl)/\(pkg.downloadUrl)") else {
            throw URLError(.badURL)
        }

        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let data = try await packageFetcher(request)
        try Task.checkCancellation()

        // Verify Hash
        let digest = SHA256.hash(data: data)
        let computedHash = digest.compactMap { String(format: "%02x", $0) }.joined()

        guard computedHash.lowercased() == pkg.sha256.lowercased() else {
            AppLogger.database.error("Package install refused; downloaded file does not match its index hash")
            throw URLError(.cannotDecodeRawData) // Or a custom error
        }

        // Inspect the module before anything in the plugins directory changes, so an incompatible or
        // unreadable package never replaces the installed file.
        let reading: PluginPackageReading
        do {
            reading = try await PluginPackageReading.readInBackground(
                downloaded: data,
                scratchDirectory: scratchDirectory,
                supported: supportedABI
            )
        } catch let error as PluginPackageInspectionError {
            AppLogger.database.error("Package install refused; the package could not be checked")
            throw error
        } catch {
            AppLogger.database.error("Package install refused; downloaded file is not a readable source")
            throw PluginPackageInspectionError.unreadablePackage
        }
        switch reading.installRefusal {
        case nil:
            break
        case .incompatible(let incompatibility)?:
            AppLogger.database.error("Package install refused; the package can't run in this version of Ito")
            throw incompatibility
        case .unreadable?:
            AppLogger.database.error("Package install refused; downloaded module is damaged or unsupported")
            throw PluginPackageInspectionError.unreadablePackage
        }

        // The last point a cancel stops the install with nothing installed: once the file is written below, the
        // install is committed and runs to its publish or its rollback.
        try Task.checkCancellation()

        // From the write to the publish, or to the rollback, this install is the only change to the plugin
        // directory, so it runs holding the directory gate. Every rollback is followed by a republish of
        // what the disk now holds.
        try await directoryGate.withLease { lease in
            let fileManager = FileManager.default

            if !fileManager.fileExists(atPath: pluginsDirectory.path) {
                try fileManager.createDirectory(at: pluginsDirectory, withIntermediateDirectories: true)
            }

            let previousData: Data?
            if fileManager.fileExists(atPath: destUrl.path) {
                previousData = try Data(contentsOf: destUrl)
            } else {
                previousData = nil
            }
            try data.write(to: destUrl, options: .atomic)

            AppLogger.database.debug("Package installed")

            do {
                try await pluginStatePublisher?.publishInstalledPluginStateLocked(lease)
            } catch {
                do {
                    if let previousData {
                        try previousData.write(to: destUrl, options: .atomic)
                    } else if fileManager.fileExists(atPath: destUrl.path) {
                        try fileManager.removeItem(at: destUrl)
                    }
                } catch {
                    throw RepositoryPackageInstallationError.rollbackFailed
                }
                // Republish what the disk now holds. A failed strict publish publishes nothing itself, so for changes
                // made inside the gate this only clears the runner caches. It covers changes made outside the gate,
                // such as a plugin file replaced by another process after the state was last published.
                await pluginStatePublisher?.reloadInstalledPluginsLocked(lease)
                throw error
            }
        }
    }

    private func resolvedPluginsDirectory() throws -> URL {
        if let configuredPluginsDirectory {
            return configuredPluginsDirectory.standardizedFileURL
        }
        guard let appSupportDir = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw URLError(.cannotCreateFile)
        }
        return appSupportDir.appendingPathComponent("Plugins", isDirectory: true).standardizedFileURL
    }

    private func packageDestinationURL(packageID: String, pluginsDirectory: URL) throws -> URL {
        let allowedCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        guard let firstCharacter = packageID.unicodeScalars.first,
              CharacterSet.alphanumerics.contains(firstCharacter),
              packageID.unicodeScalars.allSatisfy(allowedCharacters.contains) else {
            throw RepositoryPackageInstallationError.invalidPackageIdentifier
        }

        let standardizedDirectory = pluginsDirectory.standardizedFileURL
        let destination = standardizedDirectory
            .appendingPathComponent("\(packageID).ito", isDirectory: false)
            .standardizedFileURL
        guard destination.deletingLastPathComponent().standardizedFileURL.path == standardizedDirectory.path else {
            throw RepositoryPackageInstallationError.invalidPackageIdentifier
        }
        return destination
    }

    private func withRepositoryMutation<Value>(
        _ operation: () async throws -> Value
    ) async throws -> Value {
        await repositoryMutationGate.acquire()
        if Task.isCancelled {
            await repositoryMutationGate.release()
            throw CancellationError()
        }
        do {
            let value = try await operation()
            await repositoryMutationGate.release()
            return value
        } catch {
            await repositoryMutationGate.release()
            throw error
        }
    }
}

/// What first-run onboarding needs of the repository manager: the default repository's fresh index, one install it
/// can cancel, and the compatibility verdict the row status is judged by.
@MainActor
protocol OnboardingRepositoryManaging: AnyObject {
    var repositories: [Repository] { get }
    var repositoriesPublisher: AnyPublisher<[Repository], Never> { get }
    /// Adds the repository when absent (fetch + insert), otherwise refreshes it. Returns the fresh index; throws the
    /// underlying error.
    func loadIndex(forRepository url: String) async throws -> RepoIndex
    func installPackage(_ package: RepoPackage, repositoryURL: String) async throws
    /// Cancels the in-flight install of `packageID`, if any. Safe when none.
    func cancelPackageInstallation(packageID: String)
    func compatibilityRefusal(for package: RepoPackage) -> PluginIncompatibility?
}

extension RepoManager: OnboardingRepositoryManaging {}
