import Foundation
import Testing
import ito_runner
@testable import Ito

struct PluginActionTransferTests {
    @Test func unknownLengthReceiptOverflowFailsWithoutTruncatingOrClaimingRollback() async throws {
        let probe = try Probe(mutation: true)
        defer { probe.cleanup() }
        ActionTransferProtocol.register(host: probe.host, reply: .body(Data(repeating: 65, count: 64 * 1_024 + 1)))
        await #expect(throws: PluginActionFailure.sizeLimit) { try await probe.run() }
        #expect(probe.evidence.isUnknown)
    }

    @Test func invalidUTF8IsNeverAnUploadSuccess() async throws {
        let probe = try Probe(mutation: true)
        defer { probe.cleanup() }
        ActionTransferProtocol.register(host: probe.host, reply: .body(Data([0xff, 0xfe])))
        await #expect(throws: PluginActionFailure.invalidResponse) { try await probe.run() }
    }

    @Test func multipartRedirectIsRefusedEvenIfTargetPolicyWouldAllowIt() async throws {
        let probe = try Probe(mutation: true)
        defer { probe.cleanup() }
        ActionTransferProtocol.register(host: probe.host, reply: .redirect)
        await #expect(throws: PluginActionFailure.policyDenied) { try await probe.run() }
        #expect(ActionTransferProtocol.requestCount(host: probe.host) == 1)
        #expect(probe.evidence.isUnknown)
    }

    @Test func fourthDownloadRedirectIsNeverRequested() async throws {
        let probe = try Probe(mutation: false)
        defer { probe.cleanup() }
        ActionTransferProtocol.register(host: probe.host, reply: .redirect)
        await #expect(throws: PluginActionFailure.policyDenied) { try await probe.run() }
        #expect(ActionTransferProtocol.requestCount(host: probe.host) == 4)
    }

    @Test func cancellationAfterDispatchCannotBecomeNotSent() async throws {
        let probe = try Probe(mutation: true)
        defer { probe.cleanup() }
        let started = ActionTransferSignal()
        ActionTransferProtocol.register(host: probe.host, reply: .hang(started))
        let task = Task { try await probe.run() }
        await started.wait()
        probe.delegate.cancel()
        await #expect(throws: (any Error).self) { try await task.value }
        #expect(probe.evidence.isUnknown)
    }

    private final class Probe: @unchecked Sendable {
        let host = UUID().uuidString.lowercased() + ".example"
        let evidence = PluginActionDispatchEvidence()
        let delegate: PluginActionTransferDelegate
        let root: URL
        let files: PluginActionFileStore
        let invocation = UUID()
        let mutation: Bool

        init(mutation: Bool) throws {
            self.mutation = mutation
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            files = try PluginActionFileStore(root: root)
            try files.begin(invocation: invocation)
            delegate = PluginActionTransferDelegate(pluginID: "plugin.action.tests",
                trust: PluginTrustStore(keychain: InMemoryPluginSecretKeychain()), files: files,
                invocation: invocation, downloadHandle: nil, evidence: evidence, mutation: mutation,
                admit: { $0() }, check: {}, redirect: { $0 })
        }

        func run() async throws -> HttpReceipt {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ActionTransferProtocol.self]
            let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            var request = URLRequest(url: URL(string: "https://\(host)/start")!)
            request.httpMethod = mutation ? "POST" : "GET"
            return try await withCheckedThrowingContinuation { continuation in
                delegate.start(session.dataTask(with: request), continuation: continuation)
            }
        }

        func cleanup() {
            files.revoke(invocation: invocation)
            ActionTransferProtocol.unregister(host: host)
            try? FileManager.default.removeItem(at: root)
        }
    }
}

private class ActionTransferProtocol: URLProtocol, @unchecked Sendable {
    enum Reply: Sendable { case body(Data), redirect, hang(ActionTransferSignal) }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var replies: [String: Reply] = [:]
    nonisolated(unsafe) private static var counts: [String: Int] = [:]

    static func register(host: String, reply: Reply) { lock.withLock { replies[host] = reply; counts[host] = 0 } }
    static func unregister(host: String) { lock.withLock { replies[host] = nil; counts[host] = nil } }
    static func requestCount(host: String) -> Int { lock.withLock { counts[host] ?? 0 } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host,
              let reply = Self.lock.withLock({ () -> Reply? in
                  Self.counts[host, default: 0] += 1
                  return Self.replies[host]
              }) else { client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return }
        switch reply {
        case .body(let data):
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case .redirect:
            let target = url.appendingPathComponent("next")
            let response = HTTPURLResponse(url: url, statusCode: 307, httpVersion: "HTTP/1.1",
                                           headerFields: ["Location": target.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
        case .hang(let started): Task { await started.signal() }
        }
    }
    override func stopLoading() {}
}

private actor ActionTransferSignal {
    private var signalled = false
    private var continuations: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if signalled { return }
        await withCheckedContinuation { continuations.append($0) }
    }
    func signal() {
        signalled = true
        let pending = continuations
        continuations.removeAll()
        pending.forEach { $0.resume() }
    }
}
