import Combine
import Foundation
import GRDB
import ito_runner
import Testing
import WebKit
@testable import Ito

@MainActor
struct SourceRuntimeRebuildAuthorityTests {
    private static let site = "https://example.com"

    private static func plugin(_ id: String) -> InstalledPlugin {
        InstalledPlugin(
            url: URL(fileURLWithPath: "/test/\(id).ito"),
            info: PluginInfo(id: id, name: id, version: "1.0", minAppVersion: "1.0", type: .manga),
            iconData: nil,
            binary: makeRunnableBinary()
        )
    }

    private func cookie(_ value: String = "v") throws -> HTTPCookie {
        try #require(HTTPCookie(properties: [.name: "session", .value: value, .domain: ".example.com", .path: "/"]))
    }

    // MARK: Publication

    @Test func aPublicationRetiresTheOldSurfacesAndTheSameSourceThenGetsAFreshStore() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let jar = PluginCookieJar(keychain: InMemoryPluginSecretKeychain())
        let settings = PluginSettingsStore(dbPool: database.dbPool, cookies: jar, networkPolicy: NetworkPolicyCenter())
        let manager = PluginManager(
            pluginSettingsStore: settings, pluginsDirectory: database.databaseURL.deletingLastPathComponent(),
            runnerLoader: { _, _, _ in ItoRunner() }
        )
        let websites = manager.websiteContexts
        manager.publishPreparedInstalledPlugins(["source.a": Self.plugin("source.a"), "source.b": Self.plugin("source.b")])
        let context = settings.networkContexts.context(pluginID: "source.a", makeTestNetworkOperation())

        let oldStore = try websites.store(for: context)
        let oldCoordinator = try websites.cookieCoordinator(for: context, site: Self.site, cookieJar: jar)
        #expect(await oldCoordinator.hydrate())
        var oldSurfaceRetired = false
        #expect(websites.observeRetirement(for: context, store: oldStore) { oldSurfaceRetired = true } != nil)

        // An unrelated source's installation republishes everything; the same account and scope continue.
        manager.publishPreparedInstalledPlugins([
            "source.a": Self.plugin("source.a"), "source.b": Self.plugin("source.b"), "source.c": Self.plugin("source.c")
        ])

        #expect(oldSurfaceRetired && oldCoordinator.isRetired)
        let newStore = try websites.store(for: context)
        #expect(newStore !== oldStore)
        let newCoordinator = try websites.cookieCoordinator(for: context, site: Self.site, cookieJar: jar)
        #expect(newCoordinator !== oldCoordinator && newCoordinator.hasCurrentAuthority)
        #expect(await newCoordinator.hydrate())
        // The retired coordinator stays dead: it cannot resurrect cookies through the replacement's epoch.
        await newStore.httpCookieStore.setCookie(try cookie("fresh"))
        #expect(await oldCoordinator.barrier() == .init(applied: false, persisted: false))
        #expect(await newCoordinator.barrier() == .init(applied: true, persisted: true))
        let url = try #require(URL(string: Self.site))
        #expect(jar.cookies(pluginID: "source.a", for: url).map(\.value) == ["fresh"])
        // An observer bound to the retired store is refused, never attached to its replacement.
        var lateRetired = false
        #expect(websites.observeRetirement(for: context, store: oldStore) { lateRetired = true } == nil && lateRetired)
    }

    @Test func aRemovedSourceStaysBlockedUntilItIsInstalledAgain() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let jar = PluginCookieJar(keychain: InMemoryPluginSecretKeychain())
        let settings = PluginSettingsStore(dbPool: database.dbPool, cookies: jar, networkPolicy: NetworkPolicyCenter())
        let manager = PluginManager(
            pluginSettingsStore: settings, pluginsDirectory: database.databaseURL.deletingLastPathComponent(),
            runnerLoader: { _, _, _ in ItoRunner() }
        )
        let websites = manager.websiteContexts
        manager.publishPreparedInstalledPlugins(["source.a": Self.plugin("source.a"), "source.b": Self.plugin("source.b")])
        let removed = settings.networkContexts.context(pluginID: "source.a", makeTestNetworkOperation())
        let kept = settings.networkContexts.context(pluginID: "source.b", makeTestNetworkOperation())
        _ = try websites.store(for: removed)

        manager.publishPreparedInstalledPlugins(["source.b": Self.plugin("source.b")])
        #expect(throws: ProtectedSourceError(code: .staleContext)) { try websites.store(for: removed) }
        _ = try websites.store(for: kept)

        manager.publishPreparedInstalledPlugins(["source.a": Self.plugin("source.a"), "source.b": Self.plugin("source.b")])
        _ = try websites.store(for: removed)
    }

    @Test func recyclingOneSourceLeavesAnotherSourcesLiveStoreAlone() throws {
        let contexts = PluginNetworkContexts(policy: NetworkPolicyCenter())
        let websites = SourceWebsiteContexts()
        let first = contexts.context(pluginID: "source.a", makeTestNetworkOperation())
        let second = contexts.context(pluginID: "source.b", makeTestNetworkOperation())
        let firstStore = try websites.store(for: first)
        let secondStore = try websites.store(for: second)

        websites.recycle(pluginID: "source.a")

        #expect(try websites.store(for: second) === secondStore)
        #expect(try websites.store(for: first) !== firstStore)
    }

    // MARK: Runtime rebuild

    @Test func bindingTheSameContextsTwiceChangesNothing() throws {
        let contexts = PluginNetworkContexts(policy: NetworkPolicyCenter())
        let jar = PluginCookieJar(keychain: InMemoryPluginSecretKeychain())
        jar.bindAuthorization(to: contexts)
        let epoch = jar.captureWriterEpoch(pluginID: "source")
        var retirements = 0
        let observation = jar.writerRetirements.sink { retirements += 1 }
        defer { observation.cancel() }

        jar.bindAuthorization(to: contexts)

        #expect(jar.isCurrent(epoch) && retirements == 0)
    }

    @Test func rebindingToNewContextsRejectsOldWritersAndOldScopeEventsAreInert() throws {
        let old = PluginNetworkContexts(epochs: ["source": String(repeating: "a", count: 32)], policy: NetworkPolicyCenter())
        let rebuilt = PluginNetworkContexts(epochs: ["source": String(repeating: "a", count: 32)], policy: NetworkPolicyCenter())
        let jar = PluginCookieJar(keychain: InMemoryPluginSecretKeychain())
        jar.bindAuthorization(to: old)
        let oldEpoch = jar.captureWriterEpoch(pluginID: "source")
        let oldHTTPGeneration = jar.captureWriteGeneration()
        var retirements = 0
        let observation = jar.writerRetirements.sink { retirements += 1 }
        defer { observation.cancel() }

        jar.bindAuthorization(to: rebuilt)

        #expect(retirements == 1)
        #expect(!jar.isCurrent(oldEpoch))
        #expect(try jar.store([try cookie()], ifCurrent: oldEpoch) == false)
        #expect(try jar.store([try cookie()], pluginID: "source", ifCurrent: oldHTTPGeneration) == false)
        let newEpoch = jar.captureWriterEpoch(pluginID: "source")
        #expect(try jar.store([try cookie("new")], ifCurrent: newEpoch))

        old.replaceEpochs(["source": String(repeating: "b", count: 32)])
        #expect(jar.isCurrent(newEpoch) && retirements == 1)
        rebuilt.replaceEpochs(["source": String(repeating: "c", count: 32)])
        #expect(!jar.isCurrent(newEpoch) && retirements == 2)
    }

    @Test func rebuildingThePluginSettingsStoreOverTheSameJarDoesNotTrapAndRevokesTheOldRuntime() throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        let jar = PluginCookieJar(keychain: InMemoryPluginSecretKeychain())
        let first = PluginSettingsStore(dbPool: database.dbPool, cookies: jar, networkPolicy: NetworkPolicyCenter())
        let oldEpoch = jar.captureWriterEpoch(pluginID: "source")

        let second = PluginSettingsStore(dbPool: database.dbPool, cookies: jar, networkPolicy: NetworkPolicyCenter())

        #expect(first.networkContexts !== second.networkContexts)
        #expect(!jar.isCurrent(oldEpoch))
        let newEpoch = jar.captureWriterEpoch(pluginID: "source")
        first.networkContexts.replaceEpochs(["source": String(repeating: "d", count: 32)])
        #expect(jar.isCurrent(newEpoch))
    }
}
