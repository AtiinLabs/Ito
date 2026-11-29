import Foundation

/// Owns asynchronous test response delivery without transferring URLProtocol's unavailable
/// Sendable conformance. Framework properties are snapshotted synchronously; callback identity,
/// delivery and cancellation state stay behind the lock, but the lock is never held while the
/// URL loading system is called: it may cancel the request (`stopLoading`, so `cancel()`) from
/// its own thread during a callback, and waiting on each other would deadlock both threads.
final class TrackerTestResponseDelivery: @unchecked Sendable {
    private let lock = NSLock()
    private var owner: URLProtocol?
    private var client: (any URLProtocolClient)?
    private var url: URL?
    private var cancelled = false
    private var delivered = false

    func bind(to owner: URLProtocol) -> Bool {
        lock.withLock {
            guard !cancelled, self.owner == nil,
                  let client = owner.client, let url = owner.request.url else { return false }
            self.owner = owner
            self.client = client
            self.url = url
            return true
        }
    }

    func finish(status: Int, body: Data, headers: [String: String]? = nil) {
        guard let (owner, client, url) = claimDelivery() else { return }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers) else {
            client.urlProtocol(owner, didFailWithError: URLError(.badServerResponse))
            return
        }
        client.urlProtocol(owner, didReceive: response, cacheStoragePolicy: .notAllowed)
        guard !isCancelled else { return }
        client.urlProtocol(owner, didLoad: body)
        guard !isCancelled else { return }
        client.urlProtocolDidFinishLoading(owner)
    }

    func cancel() {
        lock.withLock {
            cancelled = true
            releaseIdentity()
        }
    }

    /// Marks the response delivered and hands over the callback identity, at most once and never
    /// after cancellation.
    private func claimDelivery() -> (URLProtocol, any URLProtocolClient, URL)? {
        lock.withLock {
            guard !cancelled, !delivered, let owner, let client, let url else { return nil }
            delivered = true
            releaseIdentity()
            return (owner, client, url)
        }
    }

    private var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    private func releaseIdentity() {
        owner = nil
        client = nil
        url = nil
    }
}
