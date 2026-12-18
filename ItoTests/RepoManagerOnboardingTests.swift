import CryptoKit
import Foundation
import GRDB
import Testing
@testable import Ito

/// The repository manager's side of first-run onboarding: loading the default repository's index with its real
/// error, and stopping an install that has not written anything yet.
@MainActor
struct RepoManagerOnboardingTests {
    private let repositoryURL = "https://example.com/repo"
    private let packageID = "plugin.onboarding"

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func makeIndex(version: String = "1.0", packages: [RepoPackage]? = nil) -> RepoIndex {
        RepoIndex(
            repoName: "Fixture",
            repoUrl: repositoryURL,
            description: "",
            packages: packages ?? [
                RepoPackage(
                    id: packageID, name: "Fixture", version: version, minAppVersion: "1.0", downloadUrl: "package.ito",
                    iconUrl: nil, sha256: "unused", pluginType: "manga", archived: nil, archivedReason: nil,
                    archivedDate: nil
                )
            ]
        )
    }

    private func makeScratchDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RepoManagerOnboardingTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    // MARK: - loadIndex(forRepository:)

    @Test func loadingAnAbsentRepositoryAddsItAndReturnsItsIndex() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let index = makeIndex()
        let payload = try JSONEncoder().encode(index)
        let manager = RepoManager(dbPool: database.dbPool, pluginsDirectory: nil, indexFetcher: { _ in payload })

        let loaded = try await manager.loadIndex(forRepository: repositoryURL)

        #expect(loaded == index)
        #expect(manager.repositories.map(\.url) == [repositoryURL])
        #expect(manager.repositories.first?.index == index)
        let stored = try await database.dbPool.read { db in try RepositoryRecord.fetchOne(db, key: repositoryURL) }
        // The manager stores the index it decoded, re-encoded; compare what it says, not its byte order.
        let storedIndex = try stored?.indexPayload.map { try JSONDecoder().decode(RepoIndex.self, from: $0) }
        #expect(storedIndex == index)
    }

    @Test func loadingAHeldRepositoryReplacesItsStoredIndex() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let versions = LockedValue(try JSONEncoder().encode(makeIndex(version: "1.0")))
        let manager = RepoManager(dbPool: database.dbPool, pluginsDirectory: nil, indexFetcher: { _ in versions.value })
        try await manager.addRepository(url: repositoryURL)
        versions.value = try JSONEncoder().encode(makeIndex(version: "2.0"))

        let loaded = try await manager.loadIndex(forRepository: repositoryURL)

        #expect(loaded.packages.map(\.version) == ["2.0"])
        #expect(manager.repositories.count == 1)
        #expect(manager.repositories.first?.index?.packages.map(\.version) == ["2.0"])
        let stored = try await database.dbPool.read { db in try RepositoryRecord.fetchAll(db) }
        #expect(stored.count == 1)
    }

    @Test func aRepositoryRowTheManagerHasNotLoadedYetIsFilledInNotDuplicated() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        // First-run setup leaves the default repository as a row with no index, before anything reloads.
        try await database.dbPool.write { db in
            try RepositoryRecord(url: repositoryURL, lastFetched: nil, indexPayload: nil).insert(db)
        }
        let payload = try JSONEncoder().encode(makeIndex())
        let manager = RepoManager(dbPool: database.dbPool, pluginsDirectory: nil, indexFetcher: { _ in payload })

        let loaded = try await manager.loadIndex(forRepository: repositoryURL)

        #expect(loaded.packages.count == 1)
        let stored = try await database.dbPool.read { db in try RepositoryRecord.fetchAll(db) }
        #expect(stored.map(\.url) == [repositoryURL])
        let storedIndex = try stored.first?.indexPayload.map { try JSONDecoder().decode(RepoIndex.self, from: $0) }
        #expect(storedIndex == makeIndex())
    }

    @Test func aFailedLoadThrowsTheUnderlyingErrorAndStoresNothing() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let manager = RepoManager(
            dbPool: database.dbPool,
            pluginsDirectory: nil,
            indexFetcher: { _ in throw URLError(.notConnectedToInternet) }
        )

        let error = await #expect(throws: URLError.self) {
            try await manager.loadIndex(forRepository: repositoryURL)
        }
        #expect(error?.code == .notConnectedToInternet)
        #expect(manager.repositories.isEmpty)
        let stored = try await database.dbPool.read { db in try RepositoryRecord.fetchCount(db) }
        #expect(stored == 0)
    }

    @Test func anUndecodableIndexIsADecodingErrorNotAnOfflineOne() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let manager = RepoManager(
            dbPool: database.dbPool,
            pluginsDirectory: nil,
            indexFetcher: { _ in Data("not json".utf8) }
        )

        await #expect(throws: DecodingError.self) { try await manager.loadIndex(forRepository: repositoryURL) }
    }

    // MARK: - cancelPackageInstallation(packageID:)

    @Test func cancellingBeforeTheWriteThrowsCancellationAndInstallsNothingThenTheInstallCanBeRetried() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let pluginsDirectory = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: pluginsDirectory) }
        let archive = try makeTestPluginArchiveData(id: packageID, version: "1.0", wasm: makeTestPluginWasm(abi: 3))
        let package = makePackage(sha256: sha256(archive))
        let hook = FetchHook(data: archive)
        let manager = RepoManager(
            dbPool: database.dbPool,
            pluginsDirectory: pluginsDirectory,
            packageFetcher: { _ in await hook.fetch() },
            supportedABI: 3...3
        )
        hook.manager = manager
        hook.cancelsPackageID = packageID
        let installedFile = pluginsDirectory.appendingPathComponent("\(packageID).ito")

        await #expect(throws: CancellationError.self) {
            try await manager.installPackage(package, repositoryUrl: repositoryURL)
        }
        #expect(!FileManager.default.fileExists(atPath: installedFile.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: pluginsDirectory.path).isEmpty)

        hook.cancelsPackageID = nil
        try await manager.installPackage(package, repositoryUrl: repositoryURL)
        #expect(try Data(contentsOf: installedFile) == archive)
        #expect(hook.fetchCount == 2)
    }

    @Test func aCallAfterACancelledFlightStartsAFreshInstall() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let pluginsDirectory = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: pluginsDirectory) }
        let archive = try makeTestPluginArchiveData(id: packageID, version: "1.0", wasm: makeTestPluginWasm(abi: 3))
        let package = makePackage(sha256: sha256(archive))
        let hook = FetchHook(data: archive)
        let manager = RepoManager(
            dbPool: database.dbPool,
            pluginsDirectory: pluginsDirectory,
            packageFetcher: { _ in await hook.fetch() },
            supportedABI: 3...3
        )
        hook.manager = manager
        // The first flight stops inside its download until the test lets it finish.
        hook.suspendsFirstFetch = true

        let first = Task { try await manager.installPackage(package, repositoryUrl: repositoryURL) }
        await hook.firstFetchStarted.wait()
        manager.cancelPackageInstallation(packageID: packageID)
        let second = Task { try await manager.installPackage(package, repositoryUrl: repositoryURL) }
        hook.resumeFirstFetch()

        await #expect(throws: CancellationError.self) { try await first.value }
        try await second.value
        #expect(FileManager.default.fileExists(atPath: pluginsDirectory.appendingPathComponent("\(packageID).ito").path))
        #expect(hook.fetchCount == 2)
    }

    @Test func aCancelWithNothingRunningDoesNothing() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let manager = RepoManager(dbPool: database.dbPool, pluginsDirectory: nil)

        manager.cancelPackageInstallation(packageID: packageID)
        manager.cancelPackageInstallation(packageID: "never.installed")
    }

    @Test func anInstallThatAlreadyWroteItsFileEndsInstalledEvenIfCancelledLate() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let pluginsDirectory = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: pluginsDirectory) }
        let archive = try makeTestPluginArchiveData(id: packageID, version: "1.0", wasm: makeTestPluginWasm(abi: 3))
        let package = makePackage(sha256: sha256(archive))
        let publisher = CancellingPublisher(packageID: packageID)
        let manager = RepoManager(
            dbPool: database.dbPool,
            pluginsDirectory: pluginsDirectory,
            packageFetcher: { _ in archive },
            supportedABI: 3...3,
            pluginStatePublisher: publisher
        )
        publisher.manager = manager

        // The cancel arrives while the plugin state is published, after the file is on disk.
        try await manager.installPackage(package, repositoryUrl: repositoryURL)

        #expect(publisher.publishCount == 1)
        #expect(try Data(contentsOf: pluginsDirectory.appendingPathComponent("\(packageID).ito")) == archive)
    }

    // MARK: - Fixtures

    private func makePackage(sha256: String) -> RepoPackage {
        RepoPackage(
            id: packageID, name: "Fixture", version: "1.0", minAppVersion: "1.0", downloadUrl: "package.ito",
            iconUrl: nil, sha256: sha256, pluginType: "manga", archived: nil, archivedReason: nil,
            archivedDate: nil, abi: 3
        )
    }
}

/// A value read from `@Sendable` fetchers while the test changes it between calls.
private final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// The package fetcher of an install test: counts downloads, can cancel the install from inside its download, and
/// can hold the first download until the test resumes it.
@MainActor
private final class FetchHook {
    var manager: RepoManager?
    var cancelsPackageID: String?
    var suspendsFirstFetch = false
    private(set) var fetchCount = 0
    let firstFetchStarted = TestGate()
    private let data: Data
    private var resume: CheckedContinuation<Void, Never>?
    private var resumeRequested = false

    init(data: Data) { self.data = data }

    func fetch() async -> Data {
        fetchCount += 1
        if let id = cancelsPackageID {
            manager?.cancelPackageInstallation(packageID: id)
        }
        if suspendsFirstFetch, fetchCount == 1 {
            firstFetchStarted.open()
            if !resumeRequested {
                await withCheckedContinuation { resume = $0 }
            }
        }
        return data
    }

    func resumeFirstFetch() {
        resumeRequested = true
        resume?.resume()
        resume = nil
    }
}

/// Stands in for the plugin manager's publish step and cancels the install while it runs.
@MainActor
private final class CancellingPublisher: RepositoryPluginStatePublishing {
    var manager: RepoManager?
    private let packageID: String
    private(set) var publishCount = 0

    init(packageID: String) { self.packageID = packageID }

    func publishInstalledPluginStateLocked(_ lease: PluginDirectoryLease) async throws {
        publishCount += 1
        manager?.cancelPackageInstallation(packageID: packageID)
    }

    func reloadInstalledPluginsLocked(_ lease: PluginDirectoryLease) async {}
}
