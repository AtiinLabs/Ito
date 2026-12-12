import Foundation
import BangumiSDK
import Testing
@testable import Ito

final class BangumiStubURLProtocol: URLProtocol {
    struct Response: Sendable {
        let status: Int
        let body: String
    }

    struct RequestRecord: Sendable {
        let method: String
        let path: String
        let authorization: String?
        let body: String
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
        let body = request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data()
        let record = RequestRecord(
            method: request.httpMethod ?? "",
            path: request.url?.path ?? "",
            authorization: request.value(forHTTPHeaderField: "Authorization"),
            body: String(data: body, encoding: .utf8) ?? ""
        )
        Self.lock.withLock { Self.requests.append(record) }
        let handler = Self.handler
        let asyncHandler = Self.asyncHandler
        Task { [delivery, request, handler, asyncHandler] in
            let response: Response
            if let asyncHandler {
                response = await asyncHandler(request)
            } else {
                response = handler?(request) ?? Response(status: 500, body: "{}")
            }
            delivery.finish(status: response.status, body: Data(response.body.utf8), headers: ["Content-Type": "application/json"])
        }
    }

    override func stopLoading() { delivery.cancel() }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Self.self]
        return URLSession(configuration: configuration)
    }

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var bytes = [UInt8](repeating: 0, count: 1024)
        var result = Data()
        while true {
            let count = stream.read(&bytes, maxLength: bytes.count)
            guard count > 0 else { break }
            result.append(bytes, count: count)
        }
        return result
    }
}

@MainActor
@Suite(.serialized)
struct BangumiTrackerTests {
    private let suiteName = "BangumiTrackerTests.\(UUID().uuidString)"
    private let defaults: UserDefaults

    init() {
        defaults = UserDefaults(suiteName: suiteName)!
        BangumiStubURLProtocol.reset()
    }

    @Test func tokenAuthenticationVerifiesUserAndPersistsOnlyInSecureStore() async throws {
        BangumiStubURLProtocol.handler = { _ in .init(status: 200, body: Self.userJSON) }
        let store = FakeTrackerCredentialStore()
        let tracker = makeTracker(store: store)

        try await tracker.authenticate(token: " secret-token ")

        #expect(tracker.isAuthenticated)
        #expect(tracker.username == "reader")
        let storedDefaults = defaults.dictionaryRepresentation().values.compactMap { $0 as? String }
        #expect(!storedDefaults.contains("secret-token"))
        let saved = try #require(await store.token(for: "bangumi"))
        let credential = try JSONDecoder().decode(BangumiCredentialRepository.Credential.self, from: Data(saved.utf8))
        #expect(credential.accessToken == "secret-token")
        #expect(credential.username == "reader")
        #expect(credential.remoteUserID == 14)
        let request = try #require(BangumiStubURLProtocol.recordedRequests.first)
        #expect(request.path == "/v0/me")
        #expect(request.authorization == "Bearer secret-token")
    }

    @Test func aVerifiedTokenRecoversMalformedStorageAndLogoutRemainsReady() async throws {
        let tracker = makeTracker(store: FakeTrackerCredentialStore(initialToken: "{broken"))
        #expect(await tracker.bootstrapCredentials() == .permanentFailure)
        BangumiStubURLProtocol.handler = { _ in .init(status: 200, body: Self.userJSON) }
        try await tracker.authenticate(token: "replacement-token")
        #expect(tracker.isAuthenticated)
        #expect(tracker.credentialBootstrapState == .ready)
        try await tracker.logout()
        #expect(!tracker.isAuthenticated)
        #expect(tracker.credentialBootstrapState == .ready)
    }

    @Test func cancellationAfterCredentialCommitPublishesTheActualSavedAccount() async throws {
        BangumiStubURLProtocol.handler = { _ in .init(status: 200, body: Self.userJSON) }
        let old = BangumiCredentialRepository.Credential(
            accessToken: "old-token", username: "old-reader", remoteUserID: 99
        )
        let encoded = try #require(String(bytes: try JSONEncoder().encode(old), encoding: .utf8))
        let store = FakeTrackerCredentialStore(initialToken: encoded)
        let repository = BangumiCredentialRepository(store: store)
        let committed = AsyncTestGate()
        let probe = BangumiCredentialBoundaryProbe(repository: repository, commitBoundary: committed)
        let tracker = BangumiTracker(
            credentialRepository: probe, usernameDefaults: defaults, session: BangumiStubURLProtocol.session()
        )
        _ = await tracker.bootstrapCredentials()
        #expect(tracker.username == "old-reader")
        let login = Task { try await tracker.authenticate(token: "replacement-token") }
        await committed.waitForAdmissions()
        login.cancel()
        await committed.open()
        await #expect(throws: CancellationError.self) { try await login.value }
        #expect(tracker.isAuthenticated)
        #expect(tracker.username == "reader")
        #expect(tracker.credentialBootstrapState == .ready)
        #expect(try await repository.currentCredential().credential.username == tracker.username)
    }

    @Test func failedCredentialRollbackCannotLeaveThePreviousAccountDisplayed() async throws {
        BangumiStubURLProtocol.handler = { _ in .init(status: 200, body: Self.userJSON) }
        let old = BangumiCredentialRepository.Credential(
            accessToken: "old-token", username: "old-reader", remoteUserID: 99
        )
        let encoded = try #require(String(bytes: try JSONEncoder().encode(old), encoding: .utf8))
        let validity = TrackerScoreIdentity()
        let expected = validity.current
        let store = BangumiRollbackFailureStore(initialToken: encoded, validity: validity)
        let repository = BangumiCredentialRepository(store: store)
        let probe = BangumiCredentialBoundaryProbe(repository: repository, additionalGuard: {
            validity.current == expected
        })
        let tracker = BangumiTracker(
            credentialRepository: probe, usernameDefaults: defaults, session: BangumiStubURLProtocol.session()
        )
        _ = await tracker.bootstrapCredentials()
        await #expect(throws: BangumiCredentialRepository.CredentialError.persistenceFailed) {
            try await tracker.authenticate(token: "replacement-token")
        }
        #expect(!tracker.isAuthenticated)
        #expect(tracker.username == nil)
        #expect(tracker.credentialBootstrapState == .permanentFailure)
        #expect(!(await repository.hasSession))
    }

    @Test(arguments: [401, 403])
    func rejectedTokenIsNeverPersisted(_ status: Int) async {
        BangumiStubURLProtocol.handler = { _ in .init(status: status, body: "{}") }
        let store = FakeTrackerCredentialStore()
        let tracker = makeTracker(store: store)

        await #expect(throws: TrackerTokenError.rejected) {
            try await tracker.authenticate(token: "rejected-token")
        }

        #expect(await store.currentToken() == nil)
        #expect(!tracker.isAuthenticated)
    }

    @Test func searchReturnsTypedIDsAndRequestedMediaType() async throws {
        BangumiStubURLProtocol.handler = { _ in
            .init(status: 200, body: """
            {"data":[{"id":42,"type":2,"name":"Romanized","name_cn":"Local title","eps":12,"total_episodes":13,"images":{}}],
             "total":1,"limit":20,"offset":0}
            """)
        }
        let tracker = try await signedInTracker()

        let results = try await tracker.searchMedia(title: " Local title ", isAnime: true)

        #expect(results.map(\.id) == ["anime:42"])
        #expect(results.first?.title == "Local title")
        #expect(results.first?.titleRomaji == "Romanized")
        #expect(results.first?.episodes == 12)
    }

    @Test func bookSearchUsesChapterCountsAndReadingPresentation() async throws {
        BangumiStubURLProtocol.handler = { _ in
            .init(status: 200, body: """
            {"data":[{"id":42,"type":1,"name":"Book","name_cn":"","eps":120,"total_episodes":0,"images":{}}],
             "total":1,"limit":20,"offset":0}
            """)
        }
        let tracker = try await signedInTracker()
        let book = try #require(try await tracker.searchMedia(title: "Book", isAnime: false).first)
        #expect(book.id == "book:42")
        #expect(book.chapters == 120)
        #expect(book.isReadingFormat)
        #expect(book.episodes == nil)
    }

    @Test func readsCollectionAndMapsOnlyProgressAndState() async throws {
        BangumiStubURLProtocol.handler = { request in
            Self.route(request, collectionState: 3, progress: 4)
        }
        let tracker = try await signedInTracker()
        let session = TrackerScoreSession(format: nil, identity: tracker.scoreEditingIdentity)

        let entry = try await tracker.getMediaListEntry(mediaId: "book:42", scoreSession: session)

        #expect(entry?.status == "CURRENT")
        #expect(entry?.progress == 4)
        #expect(entry?.score == nil)
        #expect(entry?.startDate == nil)
        #expect(entry?.finishDate == nil)
    }

    @Test func inaccessibleCollectionIsAnErrorAndNeverTreatedAsMissing() async throws {
        BangumiStubURLProtocol.handler = { request in
            if request.url?.path == "/v0/me" { return .init(status: 200, body: Self.userJSON) }
            if request.url?.path == "/v0/subjects/42" { return .init(status: 200, body: Self.bookJSON) }
            return .init(status: 404, body: "{}")
        }
        let tracker = try await signedInTracker()
        let session = TrackerScoreSession(format: nil, identity: tracker.scoreEditingIdentity)

        await #expect(throws: BangumiTrackerError.collectionUnavailable) {
            _ = try await tracker.getMediaListEntry(mediaId: "book:42", scoreSession: session)
        }
    }

    @Test func bookUpdatesContainOnlyForwardProgressAndStatusFields() async throws {
        let remote = BangumiRemoteProgress(4)
        BangumiStubURLProtocol.asyncHandler = { request in
            if request.httpMethod == "PATCH" {
                await remote.advance(to: 7)
                return .init(status: 204, body: "")
            }
            return Self.route(request, collectionState: 3, progress: await remote.value)
        }
        let tracker = try await signedInTracker()

        try await tracker.updateEntry(mediaId: "book:42", progress: 7, status: nil, score: nil, scoreSession: nil)
        try await tracker.updateEntry(mediaId: "book:42", progress: 2, status: nil, score: nil, scoreSession: nil)

        let patches = BangumiStubURLProtocol.recordedRequests.filter { $0.method == "PATCH" }
        let patch = try #require(patches.first)
        #expect(patches.count == 1)
        #expect(patch.path == "/v0/users/-/collections/42")
        #expect(try JSONSerialization.jsonObject(with: Data(patch.body.utf8)) as? [String: Int] == ["ep_status": 7])
    }

    @Test func queuedWritesReadTheAcknowledgedProgressBeforeDecidingTheNextPatch() async throws {
        let gate = AsyncTestGate()
        let remote = BangumiRemoteProgress(4)
        BangumiStubURLProtocol.asyncHandler = { request in
            if request.httpMethod == "PATCH" {
                await gate.enter()
                await remote.advance(to: 7)
                return .init(status: 204, body: "")
            }
            return Self.route(request, collectionState: 3, progress: await remote.value)
        }
        let tracker = try await signedInTracker()
        let first = Task { try await tracker.updateProgress(mediaId: "book:42", progress: 7, status: nil) }
        await gate.waitForAdmissions()
        var next: Task<Void, any Error>?
        await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
            next = Task { @MainActor in
                started.resume()
                try await tracker.updateProgress(mediaId: "book:42", progress: 6, status: nil)
            }
        }
        let queued = try #require(next)
        await gate.open()
        try await first.value
        try await queued.value
        #expect(await remote.value == 7)
        #expect(BangumiStubURLProtocol.recordedRequests.filter { $0.method == "PATCH" }.count == 1)
    }

    @Test func explicitStatusAndProgressPartialFailureIsReported() async throws {
        BangumiStubURLProtocol.handler = { request in
            if request.httpMethod == "PATCH" {
                let count = BangumiStubURLProtocol.recordedRequests.filter { $0.method == "PATCH" }.count
                return .init(status: count == 1 ? 204 : 500, body: "")
            }
            return Self.route(request, collectionState: 1, progress: 0)
        }
        let tracker = try await signedInTracker()

        await #expect(throws: BangumiTrackerError.partialUpdate) {
            try await tracker.updateEntry(
                mediaId: "book:42", progress: 1, status: "CURRENT", score: nil, scoreSession: nil
            )
        }

        #expect(BangumiStubURLProtocol.recordedRequests.filter { $0.method == "PATCH" }.count == 2)
    }

    @Test func accountChangeDuringCapturedReadRejectsTheResponse() async throws {
        let gate = AsyncTestGate()
        BangumiStubURLProtocol.handler = { request in
            Self.route(request, collectionState: 3, progress: 4)
        }
        let tracker = try await signedInTracker()
        let session = TrackerScoreSession(format: nil, identity: tracker.scoreEditingIdentity)
        BangumiStubURLProtocol.asyncHandler = { request in
            if request.url?.path == "/v0/subjects/42" { await gate.enter() }
            return Self.route(request, collectionState: 3, progress: 4)
        }
        let read = Task { try await tracker.getMediaListEntry(mediaId: "book:42", scoreSession: session) }
        await gate.waitForAdmissions()
        try await tracker.logout()
        await gate.open()

        await #expect(throws: TrackerScoreEditingError.accountChanged) { _ = try await read.value }
    }

    @Test func unknownCollectionStateCannotBeOverwritten() async throws {
        BangumiStubURLProtocol.handler = { Self.route($0, collectionState: 99, progress: 4) }
        let tracker = try await signedInTracker()

        await #expect(throws: BangumiTrackerError.unsupportedRemoteStatus(99)) {
            try await tracker.updateProgress(mediaId: "book:42", progress: 7, status: "CURRENT")
        }
        #expect(!BangumiStubURLProtocol.recordedRequests.contains { $0.method == "PATCH" })
    }

    @Test func expiredOrInsufficientTokenPromptsRenewalWithoutRemovingTheSession() async throws {
        BangumiStubURLProtocol.handler = { request in
            if request.httpMethod == "PATCH" { return .init(status: 403, body: "{}") }
            return Self.route(request, collectionState: 3, progress: 4)
        }
        let tracker = try await signedInTracker()
        let identity = tracker.scoreEditingIdentity

        await #expect(throws: BangumiTrackerError.tokenRejected) {
            try await tracker.updateProgress(mediaId: "book:42", progress: 7, status: nil)
        }
        #expect(tracker.isAuthenticated)
        #expect(tracker.scoreEditingIdentity == identity)
    }

    @Test(arguments: [2, 3])
    func animeProgressPreservesEpisodeFlagsAndRequiresTheRequestedCounter(_ target: Int) async throws {
        let remote = BangumiRemoteProgress(1)
        BangumiStubURLProtocol.asyncHandler = { request in
            if request.httpMethod == "PATCH" { await remote.advance(to: 2) }
            if request.url?.path == "/v0/users/reader/collections/42" {
                return .init(status: 200, body:
                    #"{"subject_id":42,"subject_type":2,"type":3,"ep_status":\#(await remote.value)}"#)
            }
            return Self.animeRoute(request, malformedOffset: false)
        }
        let tracker = try await signedInTracker()
        let context = TrackerScoreSession(format: nil, identity: tracker.scoreEditingIdentity)
        if target == 3 {
            await #expect(throws: BangumiTrackerError.unconfirmedProgress) {
                try await tracker.updateEntry(
                    mediaId: "anime:42", progress: target, status: nil, score: nil, scoreSession: context
                )
            }
        } else {
            try await tracker.updateEntry(
                mediaId: "anime:42", progress: target, status: nil, score: nil, scoreSession: context
            )
        }

        let requests = BangumiStubURLProtocol.recordedRequests
        #expect(requests.filter { $0.method == "GET" && $0.path.hasSuffix("/episodes") }.count == 2)
        let patch = try #require(requests.first { $0.method == "PATCH" })
        #expect(patch.method == "PATCH")
        #expect(patch.path == "/v0/users/-/collections/42/episodes")
        let body = try #require(JSONSerialization.jsonObject(with: Data(patch.body.utf8)) as? [String: Any])
        #expect(Set(body.keys) == Set(["episode_id", "type"]))
        #expect(body["episode_id"] as? [Int] == [100])
        #expect(body["type"] as? Int == 2)
    }

    @Test func watchedAndDroppedEpisodesCannotAcknowledgeAnUnfulfilledEdit() async throws {
        BangumiStubURLProtocol.handler = { request in
            if request.url?.path.hasSuffix("/episodes") == true {
                return .init(status: 200, body: """
                {"data":[
                  {"episode":{"id":100,"type":0,"sort":13,"ep":1,"name":"one","name_cn":"","duration":""},"type":2},
                  {"episode":{"id":101,"type":0,"sort":14,"ep":2,"name":"two","name_cn":"","duration":""},"type":3}
                ],"total":2,"limit":100,"offset":0}
                """)
            }
            return Self.animeRoute(request, malformedOffset: false)
        }
        let tracker = try await signedInTracker()
        let context = TrackerScoreSession(format: nil, identity: tracker.scoreEditingIdentity)
        await #expect(throws: BangumiTrackerError.unconfirmedProgress) {
            try await tracker.updateEntry(
                mediaId: "anime:42", progress: 2, status: nil, score: nil, scoreSession: context
            )
        }
        #expect(!BangumiStubURLProtocol.recordedRequests.contains { $0.method == "PATCH" })
    }

    @Test func malformedPaginationCannotSendEvenTheStatusPartOfAnUpdate() async throws {
        BangumiStubURLProtocol.handler = { Self.animeRoute($0, malformedOffset: true) }
        let tracker = try await signedInTracker()
        await #expect(throws: BangumiTrackerError.incompleteEpisodes) {
            try await tracker.updateProgress(mediaId: "anime:42", progress: 3, status: "COMPLETED")
        }
        #expect(!BangumiStubURLProtocol.recordedRequests.contains { $0.method == "PATCH" })
    }

    @Test func non204MutationResponseDoesNotAcknowledgeTheSave() async throws {
        BangumiStubURLProtocol.handler = { request in
            if request.httpMethod == "PATCH" { return .init(status: 200, body: "{}") }
            return Self.route(request, collectionState: 3, progress: 4)
        }
        let tracker = try await signedInTracker()
        await #expect(throws: BangumiTrackerError.updateOutcomeUnknown) {
            try await tracker.updateProgress(mediaId: "book:42", progress: 7, status: nil)
        }
        #expect(BangumiStubURLProtocol.recordedRequests.filter { $0.method == "PATCH" }.count == 1)
    }

    @Test func logoutRejectsAnInFlightAcknowledgmentAndTheQueuedWrite() async throws {
        let gate = AsyncTestGate()
        BangumiStubURLProtocol.asyncHandler = { request in
            if request.httpMethod == "PATCH" {
                await gate.enter()
                return .init(status: 204, body: "")
            }
            return Self.route(request, collectionState: 3, progress: 4)
        }
        let tracker = try await signedInTracker()
        let session = TrackerScoreSession(format: nil, identity: tracker.scoreEditingIdentity)
        let first = Task {
            try await tracker.updateEntry(mediaId: "book:42", progress: 5, status: nil, score: nil, scoreSession: session)
        }
        await gate.waitForAdmissions()
        var next: Task<Void, any Error>?
        await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
            next = Task { @MainActor in
                // The call enqueues before suspending, so the resumed MainActor test can't skip admission.
                started.resume()
                try await tracker.updateEntry(
                    mediaId: "book:42", progress: 6, status: nil, score: nil, scoreSession: session
                )
            }
        }
        let queued = try #require(next)
        try await tracker.logout()
        await gate.open()
        await #expect(throws: TrackerScoreEditingError.accountChanged) { try await first.value }
        await #expect(throws: TrackerScoreEditingError.accountChanged) { try await queued.value }
        #expect(BangumiStubURLProtocol.recordedRequests.map(\.method) == ["GET", "GET", "PATCH"])
    }

    @Test func logoutInvalidatesAnOutstandingTokenVerification() async throws {
        let gate = AsyncTestGate()
        BangumiStubURLProtocol.asyncHandler = { _ in
            await gate.enter()
            return .init(status: 200, body: Self.userJSON)
        }
        let store = FakeTrackerCredentialStore()
        let tracker = makeTracker(store: store)
        let login = Task { try await tracker.authenticate(token: "old-token") }
        await gate.waitForAdmissions()
        try await tracker.logout()
        await gate.open()
        await #expect(throws: TrackerScoreEditingError.accountChanged) { try await login.value }
        #expect(!tracker.isAuthenticated)
        #expect(await store.currentToken() == nil)
        #expect(await store.recordedOperations() == [.remove(providerID: "bangumi")])
    }

    @Test func supersededPersistenceCannotResurrectAStaleAuthentication() async throws {
        let writeGate = AsyncTestGate()
        BangumiStubURLProtocol.handler = { request in
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer old-token" {
                return .init(status: 200, body: Self.userJSON)
            }
            return .init(status: 401, body: "{}")
        }
        let store = FakeTrackerCredentialStore(setGates: [writeGate])
        let tracker = makeTracker(store: store)
        let oldLogin = Task { try await tracker.authenticate(token: "old-token") }
        await writeGate.waitForAdmissions()
        await #expect(throws: TrackerTokenError.rejected) {
            try await tracker.authenticate(token: "rejected-replacement")
        }
        await writeGate.open()
        await #expect(throws: TrackerScoreEditingError.accountChanged) { try await oldLogin.value }
        #expect(await store.currentToken() == nil)
        #expect(!tracker.isAuthenticated)
    }

    nonisolated private static func animeRoute(
        _ request: URLRequest, malformedOffset: Bool
    ) -> BangumiStubURLProtocol.Response {
        switch (request.httpMethod, request.url?.path) {
        case ("GET", "/v0/subjects/42"):
            .init(status: 200, body: #"{"id":42,"type":2,"name":"Title","name_cn":"","eps":3,"total_episodes":4,"images":{}}"#)
        case ("GET", "/v0/users/reader/collections/42"):
            .init(status: 200, body: #"{"subject_id":42,"subject_type":2,"type":3,"ep_status":1}"#)
        case ("GET", "/v0/users/-/collections/42/episodes"):
            episodePage(request, malformedOffset: malformedOffset)
        case ("PATCH", _):
            .init(status: 204, body: "")
        default:
            .init(status: 404, body: "{}")
        }
    }

    nonisolated private static func episodePage(
        _ request: URLRequest, malformedOffset: Bool
    ) -> BangumiStubURLProtocol.Response {
        if request.url?.query?.contains("offset=0") == true {
            return .init(status: 200, body: """
            {"data":[
              {"episode":{"id":100,"type":0,"sort":13,"ep":1,"name":"one","name_cn":"","duration":""},"type":0},
              {"episode":{"id":101,"type":0,"sort":14,"ep":2,"name":"two","name_cn":"","duration":""},"type":2}
            ],"total":4,"limit":2,"offset":0}
            """)
        }
        return .init(status: 200, body: """
        {"data":[
          {"episode":{"id":102,"type":1,"sort":1,"ep":1,"name":"special","name_cn":"","duration":""},"type":1},
          {"episode":{"id":103,"type":0,"sort":15,"ep":3,"name":"three","name_cn":"","duration":""},"type":3}
        ],"total":4,"limit":2,"offset":\(malformedOffset ? 0 : 2)}
        """)
    }

    private func makeTracker(store: FakeTrackerCredentialStore) -> BangumiTracker {
        BangumiTracker(
            credentialRepository: BangumiCredentialRepository(store: store),
            usernameDefaults: defaults,
            session: BangumiStubURLProtocol.session()
        )
    }

    private func signedInTracker() async throws -> BangumiTracker {
        let credential = BangumiCredentialRepository.Credential(
            accessToken: "test-token", username: "reader", remoteUserID: 14
        )
        let stored = try #require(String(bytes: try JSONEncoder().encode(credential), encoding: .utf8))
        let tracker = makeTracker(store: FakeTrackerCredentialStore(initialToken: stored))
        _ = await tracker.bootstrapCredentials()
        return tracker
    }

    nonisolated private static let userJSON = #"{"id":14,"username":"reader","nickname":"Reader"}"#
    nonisolated private static let bookJSON = #"{"id":42,"type":1,"name":"Title","name_cn":"","eps":0,"total_episodes":120,"images":{}}"#

    nonisolated private static func route(
        _ request: URLRequest, collectionState: Int, progress: Int
    ) -> BangumiStubURLProtocol.Response {
        switch request.url?.path {
        case "/v0/me": .init(status: 200, body: userJSON)
        case "/v0/subjects/42": .init(status: 200, body: bookJSON)
        case "/v0/users/reader/collections/42":
            .init(status: 200, body: #"{"subject_id":42,"subject_type":1,"type":\#(collectionState),"ep_status":\#(progress)}"#)
        default: .init(status: 404, body: "{}")
        }
    }
}

private actor BangumiCredentialBoundaryProbe: BangumiCredentialProviding {
    nonisolated let scoreIdentity: TrackerScoreIdentity
    private let repository: BangumiCredentialRepository
    private let commitBoundary: AsyncTestGate?
    private let additionalGuard: @Sendable () -> Bool

    init(
        repository: BangumiCredentialRepository,
        commitBoundary: AsyncTestGate? = nil,
        additionalGuard: @escaping @Sendable () -> Bool = { true }
    ) {
        self.repository = repository
        self.commitBoundary = commitBoundary
        self.additionalGuard = additionalGuard
        scoreIdentity = repository.scoreIdentity
    }

    func bootstrap() async -> (state: BangumiCredentialRepository.BootstrapState, isSignedIn: Bool) {
        await repository.bootstrap()
    }

    func currentCredential() async throws -> BangumiCredentialRepository.Session {
        try await repository.currentCredential()
    }

    func currentPresentation() async -> BangumiCredentialRepository.Presentation? {
        await repository.currentPresentation()
    }

    func persist(
        _ credential: BangumiCredentialRepository.Credential,
        isCurrent: @escaping @Sendable () -> Bool
    ) async throws -> UUID {
        let additionalGuard = self.additionalGuard
        let identity = try await repository.persist(credential, isCurrent: { isCurrent() && additionalGuard() })
        await commitBoundary?.enter()
        return identity
    }

    func logout() async throws -> UUID {
        try await repository.logout()
    }
}

private actor BangumiRollbackFailureStore: TrackerCredentialStoring {
    private var stored: String?
    private var wroteReplacement = false
    private let validity: TrackerScoreIdentity

    init(initialToken: String, validity: TrackerScoreIdentity) {
        stored = initialToken
        self.validity = validity
    }

    func token(for providerID: String) -> String? { stored }

    func setToken(_ token: String, for providerID: String) throws {
        guard !wroteReplacement else { throw TrackerCredentialStoreError.invalidData }
        stored = token
        wroteReplacement = true
        validity.rotate()
    }

    func removeToken(for providerID: String) { stored = nil }
}

private actor BangumiRemoteProgress {
    private(set) var value: Int
    init(_ value: Int) { self.value = value }
    func advance(to value: Int) { self.value = value }
}
