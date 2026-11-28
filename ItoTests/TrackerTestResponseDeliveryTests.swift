import Foundation
import Testing

/// Records URL loading callbacks; `onReceive` runs inside the response callback, on the delivering thread.
private final class RecordingProtocolClient: NSObject, URLProtocolClient, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    var onReceive: (() -> Void)?

    var events: [String] { lock.withLock { recorded } }

    private func record(_ event: String) { lock.withLock { recorded.append(event) } }

    func urlProtocol(_ protocol: URLProtocol, didReceive response: URLResponse, cacheStoragePolicy policy: URLCache.StoragePolicy) {
        record("response")
        onReceive?()
    }

    func urlProtocol(_ protocol: URLProtocol, didLoad data: Data) { record("data") }
    func urlProtocolDidFinishLoading(_ protocol: URLProtocol) { record("finished") }
    func urlProtocol(_ protocol: URLProtocol, didFailWithError error: Error) { record("failed") }
    func urlProtocol(_ protocol: URLProtocol, wasRedirectedTo request: URLRequest, redirectResponse: URLResponse) {}
    func urlProtocol(_ protocol: URLProtocol, cachedResponseIsValid cachedResponse: CachedURLResponse) {}
    func urlProtocol(_ protocol: URLProtocol, didReceive challenge: URLAuthenticationChallenge) {}
    func urlProtocol(_ protocol: URLProtocol, didCancel challenge: URLAuthenticationChallenge) {}
}

struct TrackerTestResponseDeliveryTests {
    /// URL loading may cancel a request from its own thread while a response callback is running.
    /// Delivery must not hold its lock across callbacks, or the two threads wait on each other.
    @Test func cancellingFromAnotherThreadDuringACallbackDoesNotWaitOnDelivery() throws {
        let client = RecordingProtocolClient()
        let url = try #require(URL(string: "https://tracker.invalid/entry"))
        let owner = URLProtocol(request: URLRequest(url: url), cachedResponse: nil, client: client)
        let delivery = TrackerTestResponseDelivery()
        #expect(delivery.bind(to: owner))

        let cancelled = DispatchSemaphore(value: 0)
        let cancellationFinished = LockedValue(false)
        client.onReceive = {
            Thread.detachNewThread {
                delivery.cancel()
                cancelled.signal()
            }
            cancellationFinished.withLock { $0 = cancelled.wait(timeout: .now() + 5) == .success }
        }
        delivery.finish(status: 200, body: Data("{}".utf8))

        #expect(cancellationFinished.withLock { $0 })
        // A request cancelled mid-delivery receives nothing after its response.
        #expect(client.events == ["response"])
    }
}

/// A minimal lock-protected value for the test's cross-thread result.
private final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func withLock<Result>(_ body: (inout Value) -> Result) -> Result {
        lock.withLock { body(&value) }
    }
}
