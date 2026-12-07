import Foundation
import Testing
import ito_runner
@testable import Ito

/// Fails every request the way a stalled connection does: after it may have been sent.
private final class TimingOutURLProtocol: URLProtocol, @unchecked Sendable {
    // swiftlint:disable:next static_over_final_class
    override class func canInit(with request: URLRequest) -> Bool { true }
    // swiftlint:disable:next static_over_final_class
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.timedOut)) }
    override func stopLoading() {}
}

struct PluginOperationNetworkUncertaintyTests {
    private func module() -> PluginOperationNetworkModule {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TimingOutURLProtocol.self]
        return PluginOperationNetworkModule(
            network: PluginCompletionNetModule(configuration: configuration), validate: {}, validateRequest: nil)
    }

    private func fail(_ module: PluginOperationNetworkModule, method: String, body: [UInt8]? = nil) async {
        let request = NetRequest(url: "https://server.invalid/api", method: method, headers: [:], body: body)
        await #expect(throws: (any Error).self) {
            _ = try await module.fetch(request: request, context: makeTestNetworkContext())
        }
    }

    @Test(arguments: ["GET", "HEAD", "OPTIONS", "get"])
    func aFailedReadNeverMakesTheOperationUncertain(method: String) async {
        let module = module()
        await fail(module, method: method)
        #expect(module.settlement == .definitive)
        #expect(module.didDispatchRequest)
        #expect(!module.didDispatchMutation)
    }

    @Test(arguments: ["POST", "PATCH", "PUT", "DELETE"])
    func aFailedMutationMayHaveReachedTheServer(method: String) async {
        let module = module()
        await fail(module, method: method, body: Array("{}".utf8))
        #expect(module.settlement == .unknown)
        #expect(module.didDispatchMutation)
    }

    @Test func aReadFailureNeverMasksNorCreatesUncertaintyForALaterSuccessfulRun() async {
        let module = module()
        await fail(module, method: "GET")
        await fail(module, method: "GET")
        #expect(module.settlement == .definitive)
    }

    @Test func aReadThatCarriesABodyIsTreatedAsAMutation() async {
        let module = module()
        await fail(module, method: "GET", body: Array("x".utf8))
        #expect(module.settlement == .unknown)
    }
}
