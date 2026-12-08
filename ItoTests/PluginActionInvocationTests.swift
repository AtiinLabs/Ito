import Foundation
import Testing
import ito_runner
@testable import Ito

struct PluginActionInvocationTests {
    private func makeInvocation(now: @escaping @Sendable () -> TimeInterval = { 100 }) throws -> PluginActionInvocation {
        let base = try PluginServerBase.normalize("https://server.example/api")
        let scope = PluginServerScope(serverScopeId: "scope", serverIdentity: base.identity,
                                      accountGeneration: "account", epoch: "epoch")
        let binding = PluginOriginBinding(pluginID: "plugin", scope: scope, base: base, consentRevision: "consent")
        return PluginActionInvocation(id: UUID(), binding: binding, now: now)
    }

    @Test func continuationIsSequentialOnceOnlyAndBoundToRetirement() throws {
        let invocation = try makeInvocation()
        #expect(try invocation.consume(SecretValue("token1")) == 1)
        #expect(throws: PluginActionFailure.replay) { try invocation.consume(SecretValue("token1")) }
        #expect(try invocation.consume(SecretValue("token2")) == 2)
        invocation.retire(.scopeChanged)
        #expect(throws: PluginActionFailure.scopeChanged) { try invocation.consume(SecretValue("token3")) }
    }

    @Test func ninthNativeStepCannotDispatch() throws {
        let invocation = try makeInvocation()
        for index in 1...8 { #expect(try invocation.consume(SecretValue("token\(index)")) == UInt32(index)) }
        #expect(throws: PluginActionFailure.replay) { try invocation.consume(SecretValue("token9")) }
    }

    @Test func retirementRejectsNewDispatchRatherThanRelyingOnTaskCancellation() throws {
        let invocation = try makeInvocation()
        invocation.retire(.scopeChanged)
        var dispatched = false
        #expect(throws: PluginActionFailure.scopeChanged) { try invocation.admitDispatch { dispatched = true } }
        #expect(!dispatched)
    }
    @Test func encodedServerTraversalCannotCrossApprovedBasePath() throws {
        let base = try PluginServerBase.normalize("https://server.example/library")
        for path in ["/library/%2e%2e/admin", "/library/a%2fb", "/library/%252e/admin", "/library-other/file"] {
            #expect(!base.contains(try #require(URL(string: "https://server.example" + path)), allowQuery: true))
        }
    }

    @Test func cancellationCannotEraseDispatchedMutationEvidence() {
        let evidence = PluginActionDispatchEvidence()
        evidence.dispatched()
        #expect(evidence.isUnknown)
        evidence.finished(definitive: false)
        #expect(evidence.isUnknown)
        evidence.dispatched()
        evidence.finished(definitive: true)
        #expect(evidence.isUnknown)
    }

    @Test func monotonicExpiryRejectsPresentationContinuationAndDispatch() throws {
        let clock = ActionInvocationClock()
        let invocation = try makeInvocation(now: { clock.now })
        clock.advance(30 * 60)
        #expect(throws: PluginActionFailure.expired) { try invocation.consume(SecretValue("next")) }
        #expect(throws: PluginActionFailure.expired) { try invocation.admitDispatch {} }
    }

    @Test func racingSameContinuationCanOnlyConsumeOnce() async throws {
        let invocation = try makeInvocation()
        let attempt: @Sendable () async -> Bool = {
            (try? invocation.consume(SecretValue("same-token"))) != nil
        }
        async let first = attempt()
        async let second = attempt()
        let results = await [first, second]
        #expect(results.filter { $0 }.count == 1)
    }
}

private final class ActionInvocationClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval = 100
    var now: TimeInterval { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
}
