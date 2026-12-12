import Foundation
import Testing
@testable import Ito

@MainActor
@Suite(.serialized)
struct BangumiTrackerBoundaryTests {
    private let defaults: UserDefaults

    init() {
        defaults = UserDefaults(suiteName: "BangumiTrackerBoundaryTests.\(UUID().uuidString)")!
        BangumiBoundaryURLProtocol.reset()
    }

    @Test func staleManualProgressDraftDoesNotOverwriteHigherRemoteProgress() async throws {
        let store = try await signedInStore()
        BangumiBoundaryURLProtocol.handler = { request in
            Self.route(request, collectionBody: #"{"subject_id":42,"subject_type":1,"type":3,"ep_status":8}"#)
        }
        let tracker = makeTracker(store: store)
        _ = await tracker.bootstrapCredentials()
        let session = TrackerScoreSession(format: nil, identity: tracker.scoreEditingIdentity)
        let operationsBeforeEdit = await store.recordedOperations()

        await #expect(throws: BangumiTrackerError.unconfirmedProgress) {
            try await tracker.updateEntry(
                mediaId: "book:42", progress: 6, status: nil, score: nil, scoreSession: session
            )
        }

        #expect(!BangumiBoundaryURLProtocol.recordedRequests.contains { $0.method == "PATCH" })
        #expect(await store.recordedOperations() == operationsBeforeEdit)
    }

    @Test func scoreMutationIsRejectedBeforeRemoteOrCredentialAccess() async throws {
        let store = FakeTrackerCredentialStore()
        let tracker = makeTracker(store: store)

        await #expect(throws: TrackerScoreEditingError.unsupportedProvider) {
            try await tracker.updateEntry(
                mediaId: "book:42", progress: nil, status: nil, score: 7, scoreSession: nil
            )
        }

        #expect(BangumiBoundaryURLProtocol.recordedRequests.isEmpty)
        #expect(await store.recordedOperations().isEmpty)
        #expect(await store.currentToken() == nil)
    }

    @Test func mismatchedSubjectOrCollectionIdentityCannotBeMutated() async throws {
        for mismatch in 0..<4 {
            BangumiBoundaryURLProtocol.reset()
            let store = try await signedInStore()
            BangumiBoundaryURLProtocol.handler = { request in
                let subject: String
                let collection: String
                switch mismatch {
                case 0:
                    subject = #"{"id":43,"type":1,"name":"Title","name_cn":"","eps":0,"total_episodes":120,"images":{}}"#
                    collection = Self.validCollection
                case 1:
                    subject = #"{"id":42,"type":2,"name":"Title","name_cn":"","eps":0,"total_episodes":120,"images":{}}"#
                    collection = Self.validCollection
                case 2:
                    subject = Self.bookSubject
                    collection = #"{"subject_id":43,"subject_type":1,"type":3,"ep_status":4}"#
                default:
                    subject = Self.bookSubject
                    collection = #"{"subject_id":42,"subject_type":2,"type":3,"ep_status":4}"#
                }
                return Self.route(request, subjectBody: subject, collectionBody: collection)
            }
            let tracker = makeTracker(store: store)
            _ = await tracker.bootstrapCredentials()

            await #expect(throws: BangumiTrackerError.invalidRemoteEntry) {
                try await tracker.updateProgress(mediaId: "book:42", progress: 7, status: nil)
            }

            #expect(!BangumiBoundaryURLProtocol.recordedRequests.contains { $0.method == "PATCH" })
        }
    }

    @Test func incompleteCollectionCannotBeTreatedAsMissingEntry() async throws {
        BangumiBoundaryURLProtocol.handler = { request in
            Self.route(
                request,
                collectionBody: #"{"subject_id":42,"subject_type":1,"type":3}"#
            )
        }
        let tracker = makeTracker(store: try await signedInStore())
        _ = await tracker.bootstrapCredentials()
        let session = TrackerScoreSession(format: nil, identity: tracker.scoreEditingIdentity)

        await #expect(throws: BangumiTrackerError.invalidRemoteEntry) {
            _ = try await tracker.getMediaListEntry(mediaId: "book:42", scoreSession: session)
        }
    }

    @Test func logoutDuringPostWriteConfirmationCannotReportSuccess() async throws {
        let confirmation = AsyncTestGate()
        BangumiBoundaryURLProtocol.asyncHandler = { request in
            if request.httpMethod == "PATCH" {
                return .init(status: 204, body: "")
            }
            if request.url?.path == "/v0/users/reader/collections/42" {
                let reads = BangumiBoundaryURLProtocol.recordedRequests.filter {
                    $0.method == "GET" && $0.path == "/v0/users/reader/collections/42"
                }.count
                if reads == 2 { await confirmation.enter() }
            }
            return Self.route(request, collectionBody: Self.validCollection)
        }
        let tracker = makeTracker(store: try await signedInStore())
        _ = await tracker.bootstrapCredentials()
        let write = Task { try await tracker.updateProgress(mediaId: "book:42", progress: 5, status: nil) }
        await confirmation.waitForAdmissions()

        try await tracker.logout()
        await confirmation.open()

        await #expect(throws: TrackerScoreEditingError.accountChanged) { try await write.value }
        #expect(!tracker.isAuthenticated)
        #expect(BangumiBoundaryURLProtocol.recordedRequests.filter { $0.method == "PATCH" }.count == 1)
        #expect(BangumiBoundaryURLProtocol.recordedRequests.filter {
            $0.method == "GET" && $0.path == "/v0/users/reader/collections/42"
        }.count == 2)
    }

    private func makeTracker(store: FakeTrackerCredentialStore) -> BangumiTracker {
        BangumiTracker(
            credentialRepository: BangumiCredentialRepository(store: store),
            usernameDefaults: defaults,
            session: BangumiBoundaryURLProtocol.session()
        )
    }

    private func signedInStore() async throws -> FakeTrackerCredentialStore {
        let credential = BangumiCredentialRepository.Credential(
            accessToken: "test-token", username: "reader", remoteUserID: 14
        )
        let encoded = try #require(String(bytes: try JSONEncoder().encode(credential), encoding: .utf8))
        return FakeTrackerCredentialStore(initialToken: encoded)
    }

    nonisolated private static let bookSubject =
        #"{"id":42,"type":1,"name":"Title","name_cn":"","eps":0,"total_episodes":120,"images":{}}"#
    nonisolated private static let validCollection =
        #"{"subject_id":42,"subject_type":1,"type":3,"ep_status":4}"#

    nonisolated private static func route(
        _ request: URLRequest, subjectBody: String = bookSubject, collectionBody: String = validCollection
    ) -> BangumiBoundaryURLProtocol.Response {
        switch request.url?.path {
        case "/v0/subjects/42": .init(status: 200, body: subjectBody)
        case "/v0/users/reader/collections/42": .init(status: 200, body: collectionBody)
        default: .init(status: 404, body: "{}")
        }
    }
}

private final class BangumiBoundaryURLProtocol: URLProtocol {
    struct Response: Sendable {
        let status: Int
        let body: String
    }

    struct RequestRecord: Sendable {
        let method: String
        let path: String
    }

    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) -> Response)?
    nonisolated(unsafe) static var asyncHandler: (@Sendable (URLRequest) async -> Response)?
    private static let lock = NSLock()
    nonisolated(unsafe) private static var requests: [RequestRecord] = []
    private let delivery = TrackerTestResponseDelivery()

    static var recordedRequests: [RequestRecord] { lock.withLock { requests } }

    static func reset() {
        lock.withLock { requests = [] }
        handler = nil
        asyncHandler = nil
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let delivery = delivery
        guard delivery.bind(to: self) else { return }
        let request = request
        Self.lock.withLock {
            Self.requests.append(RequestRecord(method: request.httpMethod ?? "", path: request.url?.path ?? ""))
        }
        let handler = Self.handler
        let asyncHandler = Self.asyncHandler
        Task { [delivery, request, handler, asyncHandler] in
            let response = await asyncHandler?(request) ?? handler?(request) ?? Response(status: 500, body: "{}")
            delivery.finish(
                status: response.status,
                body: Data(response.body.utf8),
                headers: ["Content-Type": "application/json"]
            )
        }
    }

    override func stopLoading() { delivery.cancel() }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Self.self]
        return URLSession(configuration: configuration)
    }
}
