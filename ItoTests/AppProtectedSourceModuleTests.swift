import Foundation
import Testing
import ito_runner
@testable import Ito

struct AppProtectedSourceModuleTests {
    @Test func capabilitiesAndCacheAreBoundToManifestSiteAndArtifact() async throws {
        let contexts = PluginNetworkContexts(policy: NetworkPolicyCenter())
        // A fixed clock: snapshots report the time left until expiry, so a real clock makes the
        // cached copy differ from the committed one by however many milliseconds passed.
        let cache = DerivedMaterialCache(now: { 1_000 })
        let trustGeneration = UUID()
        let firstContext = contexts.context(pluginID: "plugin.test", makeTestNetworkOperation())
        let firstModule = module(
            contexts: contexts, cache: cache, trustGeneration: trustGeneration, artifact: "artifact-a"
        )
        firstModule.beginInvocation(context: firstContext)
        let capabilities = try await firstModule.call(request: .capabilities, context: firstContext)
        #expect(capabilities == .capabilities(features: [.derivedCacheV1]))

        await #expect(throws: ProtectedSourceError(code: .invalidRequest)) {
            try await firstModule.call(
                request: .acquire(site: "https://other.example", resource: "key.v1"),
                context: firstContext
            )
        }

        guard case .lease(let lease, _) = try await firstModule.call(
            request: .acquire(site: "https://source.example", resource: "key.v1"),
            context: firstContext
        ) else {
            Issue.record("A declared website partition should grant a refresh lease")
            return
        }
        let committed = try await firstModule.call(
            request: .commit(
                lease: lease,
                candidate: ProtectedCandidateV1(
                    buildID: "b1", buildOrder: "01", payloadBase64: Data([1, 2, 3]).base64EncodedString()
                )
            ),
            context: firstContext
        )
        guard case .ready(let snapshot) = committed else {
            Issue.record("A valid candidate should publish a snapshot")
            return
        }
        firstModule.finishInvocation(context: firstContext)

        let secondContext = contexts.context(pluginID: "plugin.test", makeTestNetworkOperation())
        let sameArtifact = module(
            contexts: contexts, cache: cache, trustGeneration: trustGeneration, artifact: "artifact-a"
        )
        sameArtifact.beginInvocation(context: secondContext)
        let cached = try await sameArtifact.call(
            request: .acquire(site: "https://source.example", resource: "key.v1"),
            context: secondContext
        )
        #expect(cached == .ready(snapshot: snapshot))

        let otherArtifact = module(
            contexts: contexts, cache: cache, trustGeneration: trustGeneration, artifact: "artifact-b"
        )
        otherArtifact.beginInvocation(context: secondContext)
        guard case .lease = try await otherArtifact.call(
            request: .acquire(site: "https://source.example", resource: "key.v1"),
            context: secondContext
        ) else {
            Issue.record("A different installed artifact must not reuse the previous snapshot")
            return
        }
    }

    @Test func absentManifestWebsiteDoesNotAdvertiseCacheCapability() async throws {
        let contexts = PluginNetworkContexts(policy: NetworkPolicyCenter())
        let context = contexts.context(pluginID: "plugin.test", makeTestNetworkOperation())
        let module = AppProtectedSourceModule(
            pluginID: "plugin.test", artifactIdentity: "artifact", declaredSites: [],
            trustGeneration: UUID(), contexts: contexts, trustIsCurrent: { true },
            cache: DerivedMaterialCache()
        )
        module.beginInvocation(context: context)
        #expect(try await module.call(request: .capabilities, context: context) == .capabilities(features: []))
        await #expect(throws: ProtectedSourceError(code: .invalidRequest)) {
            try await module.call(
                request: .acquire(site: "https://source.example", resource: "key.v1"), context: context
            )
        }
    }

    private func module(
        contexts: PluginNetworkContexts,
        cache: DerivedMaterialCache,
        trustGeneration: UUID,
        artifact: String
    ) -> AppProtectedSourceModule {
        AppProtectedSourceModule(
            pluginID: "plugin.test", artifactIdentity: artifact, declaredSites: .manifest("https://source.example/home"),
            trustGeneration: trustGeneration, contexts: contexts, trustIsCurrent: { true }, cache: cache
        )
    }
}
