import CryptoKit
import Foundation
import GRDB
import ito_runner
import Testing
@testable import Ito

/// An index may list several versions of a package; the manager serves each Ito the newest one it can run, and keeps
/// the index as published so a later app version can choose again.
@MainActor
struct RepositoryCompatibleVersionTests {
    private let repositoryURL = "https://example.com/repo"
    private let host = 3...3

    private struct Version {
        var version: String
        var minAppVersion: String
        var sha256 = "0"
        var abi: Int?

        var json: String {
            let abiField = abi.map { ",\"abi\":\($0)" } ?? ""
            return """
                {"version":"\(version)","min_app_version":"\(minAppVersion)",\
                "download_url":"packages/p-v\(version).ito","sha256":"\(sha256)"\(abiField)}
                """
        }
    }

    /// A one-package index whose top-level fields describe the first version, as `ito-pkg repo` writes it.
    private func indexData(_ versions: [Version]) -> Data {
        let top = versions[0]
        let abiField = top.abi.map { ",\"abi\":\($0)" } ?? ""
        let list = versions.count > 1 ? ",\"versions\":[\(versions.map(\.json).joined(separator: ","))]" : ""
        return Data(
            """
            {"repo_name":"Repo","repo_url":"\(repositoryURL)","description":"","packages":[
            {"id":"plugin.compat","name":"Compat","version":"\(top.version)","min_app_version":"\(top.minAppVersion)",
            "download_url":"packages/p-v\(top.version).ito","sha256":"\(top.sha256)","type":"manga"\(abiField)\(list)}]}
            """.utf8
        )
    }

    private let threeVersions = [
        Version(version: "2.10.0", minAppVersion: "1.13.0"),
        Version(version: "2.9.0", minAppVersion: "1.5.0"),
        Version(version: "2.0.0", minAppVersion: "1.0.0")
    ]

    private func makeManager(
        _ database: TestDatabase,
        appVersion: String,
        pluginsDirectory: URL? = nil,
        index: LockedBox<Data>,
        packageFetcher: (@Sendable (URLRequest) async throws -> Data)? = nil
    ) -> RepoManager {
        RepoManager(
            dbPool: database.dbPool,
            pluginsDirectory: pluginsDirectory,
            packageFetcher: packageFetcher,
            indexFetcher: { _ in index.value },
            supportedABI: host,
            currentAppVersion: appVersion
        )
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    @Test func servesTheNewestVersionThisItoRunsComparingVersionsNumerically() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let manager = makeManager(database, appVersion: "1.5.0", index: LockedBox(indexData(threeVersions)))

        try await manager.addRepository(url: repositoryURL)

        let package = try #require(manager.repositories.first?.index?.packages.first)
        #expect(package.version == "2.9.0")
        #expect(package.minAppVersion == "1.5.0")
        #expect(package.downloadUrl == "packages/p-v2.9.0.ito")
        #expect(package.name == "Compat")
        #expect(package.newerVersion == "2.10.0")
        #expect(package.newerMinAppVersion == "1.13.0")
        #expect(manager.compatibilityRefusal(for: package) == nil)
    }

    @Test func servesTheNewestVersionWhenNoneFitsSoItsRequirementStillShows() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let versions = Array(threeVersions.dropLast())
        let manager = makeManager(database, appVersion: "1.0.0", index: LockedBox(indexData(versions)))

        try await manager.addRepository(url: repositoryURL)

        let package = try #require(manager.repositories.first?.index?.packages.first)
        #expect(package.version == "2.10.0")
        #expect(package.newerVersion == nil)
        #expect(manager.compatibilityRefusal(for: package) == .requiresNewerApp(minimumAppVersion: "1.13.0"))
    }

    @Test func aNewerVersionThatNeedsAnUnnamedItoIsReportedWithoutAnAppVersion() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let versions = [
            Version(version: "3.0.0", minAppVersion: "1.0.0", abi: 9),
            Version(version: "2.0.0", minAppVersion: "1.0.0", abi: 3)
        ]
        let manager = makeManager(database, appVersion: "1.5.0", index: LockedBox(indexData(versions)))

        try await manager.addRepository(url: repositoryURL)

        let package = try #require(manager.repositories.first?.index?.packages.first)
        #expect(package.version == "2.0.0")
        #expect(package.newerVersion == "3.0.0")
        #expect(package.newerMinAppVersion == nil)
    }

    @Test func aStoredIndexServesTheNewerVersionOnceTheAppIsNewerWithoutARefresh() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let index = LockedBox(indexData(threeVersions))
        let older = makeManager(database, appVersion: "1.5.0", index: index)
        try await older.addRepository(url: repositoryURL)
        #expect(older.repositories.first?.index?.packages.first?.version == "2.9.0")

        // The app was updated: nothing is fetched, the stored index is read again.
        let newer = RepoManager(
            dbPool: database.dbPool,
            pluginsDirectory: nil,
            indexFetcher: { _ in throw URLError(.notConnectedToInternet) },
            supportedABI: host,
            currentAppVersion: "1.13.0"
        )
        try await newer.reload()

        let package = try #require(newer.repositories.first?.index?.packages.first)
        #expect(package.version == "2.10.0")
        #expect(package.downloadUrl == "packages/p-v2.10.0.ito")
        #expect(package.newerVersion == nil)
    }

    @Test func theDatabaseKeepsTheIndexUnresolvedWithEveryVersion() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let manager = makeManager(database, appVersion: "1.5.0", index: LockedBox(indexData(threeVersions)))
        try await manager.addRepository(url: repositoryURL)
        #expect(manager.repositories.first?.index?.packages.first?.version == "2.9.0")

        try await manager.refreshAllReportingFailures()

        let record = try await database.dbPool.read { db in try RepositoryRecord.fetchOne(db, key: repositoryURL) }
        let payload = try #require(record?.indexPayload)
        let stored = try #require(try JSONDecoder().decode(RepoIndex.self, from: payload).packages.first)
        #expect(stored.version == "2.10.0")
        #expect(stored.versions?.map(\.version) == ["2.10.0", "2.9.0", "2.0.0"])
        let raw = try #require(try JSONSerialization.jsonObject(with: payload) as? [String: Any])
        let rawPackage = try #require((raw["packages"] as? [[String: Any]])?.first)
        #expect(rawPackage["newerVersion"] == nil)
        #expect(rawPackage["newerMinAppVersion"] == nil)
    }

    @Test func anIndexWithoutVersionsIsServedAsPublished() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let data = indexData([Version(version: "2.0.0", minAppVersion: "99.0.0", abi: 3)])
        let published = try #require(try JSONDecoder().decode(RepoIndex.self, from: data).packages.first)
        let manager = makeManager(database, appVersion: "1.5.0", index: LockedBox(data))

        try await manager.addRepository(url: repositoryURL)

        #expect(manager.repositories.first?.index?.packages.first == published)
        #expect(published.versions == nil)
        #expect(published.newerVersion == nil)
    }

    @Test(arguments: [
        #""versions": "2.0.0","#,
        #""versions": 7,"#,
        #""versions": {"version": "2.0.0"},"#,
        #""versions": null,"#,
        #""versions": [],"#,
        #""versions": [1, "x", null, {"version": "9.0.0"}],"#
    ])
    func malformedVersionsNeverCostTheIndexOrThePackage(field: String) throws {
        let json = """
            {"repo_name":"Repo","repo_url":"u","description":"","packages":[
            {\(field)"id":"a","name":"A","version":"1.0.0","min_app_version":"1.0.0",
            "download_url":"a.ito","sha256":"x","type":"manga"}]}
            """
        let package = try #require(try JSONDecoder().decode(RepoIndex.self, from: Data(json.utf8)).packages.first)
        #expect(package.version == "1.0.0")
        #expect(package.versions == nil)
    }

    @Test func aMalformedElementIsSkippedAndItsNeighboursKept() throws {
        let json = """
            {"id":"a","name":"A","version":"2.0.0","min_app_version":"1.0.0","download_url":"a2.ito","sha256":"x",
            "type":"manga","versions":[
              {"version":"2.0.0","min_app_version":"1.0.0","download_url":"a2.ito","sha256":"x"},
              {"version":"1.5.0","min_app_version":"1.0.0","download_url":"a15.ito"},
              {"version":"1.0.0","min_app_version":"1.0.0","download_url":"a1.ito","sha256":"y","abi":"three"},
              {"version":"0.9.0","min_app_version":"1.0.0","download_url":"a09.ito","sha256":"z","kinds":7}
            ]}
            """
        let package = try JSONDecoder().decode(RepoPackage.self, from: Data(json.utf8))
        #expect(package.versions?.map(\.version) == ["2.0.0", "0.9.0"])
        #expect(package.versions?.last?.kinds == nil)
    }

    @Test func installDownloadsTheChosenVersionsFileAndChecksItsHash() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CompatibleVersionInstall-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = try makeTestPluginArchiveData(
            id: "plugin.compat", version: "2.9.0", wasm: makeTestPluginWasm(abi: 3)
        )
        let requested = LockedBox<[URL]>([])
        let versions = [
            Version(version: "2.10.0", minAppVersion: "1.13.0", sha256: "ffff"),
            Version(version: "2.9.0", minAppVersion: "1.5.0", sha256: sha256(archive))
        ]
        let manager = makeManager(
            database, appVersion: "1.5.0", pluginsDirectory: directory, index: LockedBox(indexData(versions)),
            packageFetcher: { request in
                if let url = request.url { requested.value.append(url) }
                return archive
            }
        )
        try await manager.addRepository(url: repositoryURL)
        let package = try #require(manager.repositories.first?.index?.packages.first)

        try await manager.installPackage(package, repositoryUrl: repositoryURL)

        #expect(requested.value.map(\.absoluteString) == ["\(repositoryURL)/packages/p-v2.9.0.ito"])
        #expect(try Data(contentsOf: directory.appendingPathComponent("plugin.compat.ito")) == archive)
    }

    @Test func aMissingFileRetriesWithTheVersionTheFreshIndexServes() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CompatibleVersionRetry-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = try makeTestPluginArchiveData(
            id: "plugin.compat", version: "2.9.1", wasm: makeTestPluginWasm(abi: 3)
        )
        let index = LockedBox(indexData([
            Version(version: "2.10.0", minAppVersion: "1.13.0"),
            Version(version: "2.9.0", minAppVersion: "1.5.0")
        ]))
        let requested = LockedBox<[String]>([])
        let manager = makeManager(
            database, appVersion: "1.5.0", pluginsDirectory: directory, index: index,
            packageFetcher: { request in
                let url = request.url?.absoluteString ?? ""
                requested.value.append(url)
                if url.hasSuffix("p-v2.9.0.ito") { throw RepositoryPackageInstallationError.packageUnavailable }
                return archive
            }
        )
        try await manager.addRepository(url: repositoryURL)
        let package = try #require(manager.repositories.first?.index?.packages.first)
        #expect(package.version == "2.9.0")
        // Publishing 2.9.1 removed the 2.9.0 file; 2.10.0 still needs a newer Ito.
        index.value = indexData([
            Version(version: "2.10.0", minAppVersion: "1.13.0"),
            Version(version: "2.9.1", minAppVersion: "1.5.0", sha256: sha256(archive)),
            Version(version: "2.9.0", minAppVersion: "1.5.0")
        ])

        try await manager.installPackage(package, repositoryUrl: repositoryURL)

        #expect(requested.value == ["\(repositoryURL)/packages/p-v2.9.0.ito", "\(repositoryURL)/packages/p-v2.9.1.ito"])
        #expect(try Data(contentsOf: directory.appendingPathComponent("plugin.compat.ito")) == archive)
    }

    @Test func theNewerVersionNoteIsNeverEncodedOrReadFromAnIndex() throws {
        let package = RepoPackage(
            id: "a", name: "A", version: "1.0.0", minAppVersion: "1.0.0", downloadUrl: "a.ito", iconUrl: nil,
            sha256: "x", pluginType: "manga", archived: nil, archivedReason: nil, archivedDate: nil,
            newerVersion: "2.0.0", newerMinAppVersion: "9.0.0"
        )
        let encoded = try JSONEncoder().encode(package)
        let object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object["newerVersion"] == nil && object["newerMinAppVersion"] == nil)

        let json = #"{"id":"a","name":"A","version":"1.0.0","min_app_version":"1.0.0","download_url":"a.ito","sha256":"x","type":"manga","newerVersion":"2.0.0","newerMinAppVersion":"9.0.0"}"#
        let decoded = try JSONDecoder().decode(RepoPackage.self, from: Data(json.utf8))
        #expect(decoded.newerVersion == nil && decoded.newerMinAppVersion == nil)
    }

    @Test func updateStatusFollowsTheServedVersionNotTheNewestListed() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let manager = makeManager(database, appVersion: "1.5.0", index: LockedBox(indexData(threeVersions)))
        try await manager.addRepository(url: repositoryURL)
        let package = try #require(manager.repositories.first?.index?.packages.first)

        func status(installedVersion: String) -> PackageInstallStatus {
            let installed = InstalledPlugin(
                url: URL(fileURLWithPath: "/plugins/plugin.compat.ito"),
                info: PluginInfo(
                    id: "plugin.compat", name: "Compat", version: installedVersion, minAppVersion: "1.0", type: .manga
                ),
                iconData: nil,
                binary: makeRunnableBinary(abi: 3)
            )
            return PackageInstallStatus.resolve(
                for: package,
                feedRefusal: manager.compatibilityRefusal(for: package),
                installed: installed,
                supported: host
            )
        }

        #expect(status(installedVersion: "2.0.0") == .updateAvailable)
        #expect(status(installedVersion: "2.9.0") == .installed)
    }

    @Test func resolvingAnAlreadyResolvedPackageChangesNothing() throws {
        let versions = [
            RepoPackageVersion(version: "2.5.0", minAppVersion: "1.13.0", downloadUrl: "5.ito", sha256: "5"),
            RepoPackageVersion(version: "2.3.0", minAppVersion: "1.5.0", downloadUrl: "3.ito", sha256: "3")
        ]
        let package = RepoPackage(
            id: "a", name: "A", version: "2.5.0", minAppVersion: "1.13.0", downloadUrl: "5.ito", iconUrl: nil,
            sha256: "5", pluginType: "manga", archived: nil, archivedReason: nil, archivedDate: nil,
            versions: versions
        )
        let once = package.resolved(currentAppVersion: "1.5.0", supported: host)
        #expect(once.version == "2.3.0")
        #expect(once.resolved(currentAppVersion: "1.5.0", supported: host) == once)
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) {
        stored = value
    }

    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
