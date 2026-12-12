import BangumiSDK
import Combine
import Foundation
import ito_runner

nonisolated struct BangumiMediaID: Hashable, Sendable {
    let id: Int
    let subjectType: BangumiSubjectType

    var rawValue: String { "\(subjectType == .anime ? "anime" : "book"):\(id)" }

    fileprivate init(id: Int, subjectType: BangumiSubjectType) {
        self.id = id
        self.subjectType = subjectType
    }

    init?(rawValue: String) {
        let parts = rawValue.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let id = Int(parts[1]), id > 0, parts[1] == String(id) else { return nil }
        switch parts[0] {
        case "anime": self.init(id: id, subjectType: .anime)
        case "book": self.init(id: id, subjectType: .book)
        default: return nil
        }
    }
}

/// Also blocks redirects before an injected session can forward credentials.
private nonisolated final class BangumiRequestGate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var denial: (any Error)?
    private let authorities: AppNetworkAuthorityProvider?
    private let isCurrent: @Sendable () -> Bool

    init(authorities: AppNetworkAuthorityProvider?, isCurrent: @escaping @Sendable () -> Bool) {
        self.authorities = authorities
        self.isCurrent = isCurrent
    }

    var refusal: (any Error)? { lock.withLock { denial } }

    func admit() throws {
        try Task.checkCancellation()
        guard isCurrent() else { throw TrackerScoreEditingError.accountChanged }
        do {
            try authorities?.admit(.trackerWrite)
        } catch {
            lock.withLock { denial = error }
            throw error
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

private nonisolated final class BangumiAuthenticationAttempt: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true

    var isCurrent: Bool { lock.withLock { active } }

    func invalidate() { lock.withLock { active = false } }
}

private nonisolated struct BangumiRequestClient: Sendable {
    let sdk: BangumiClient
    let gate: BangumiRequestGate

    func perform<Value: Sendable>(_ operation: @Sendable (BangumiClient) async throws -> Value) async throws -> Value {
        do {
            return try await operation(sdk)
        } catch {
            // The SDK sanitizes transport failures. Preserve an app-owned preflight refusal.
            throw gate.refusal ?? error
        }
    }
}

@MainActor
public final class BangumiTracker: TrackerProvider, TrackerTokenAuthenticating, TrackerSessionEditing {
    public let identifier = BangumiCredentialRepository.providerID
    public let name = "Bangumi"
    public let tracksAnime = true
    public let supportsOAuthAuthentication = false
    let tokenCreationURL = URL(string: "https://next.bgm.tv/demo/access-token")!

    @Published private(set) var isSignedIn = false
    @Published public private(set) var username: String?
    @Published private(set) var credentialBootstrapState: BangumiCredentialRepository.BootstrapState = .notStarted

    public var isAuthenticated: Bool { isSignedIn }
    var scoreIdentity: TrackerScoreIdentity { credentialRepository.scoreIdentity }
    var scoreEditingIdentity: UUID { scoreIdentity.current }

    private typealias Credential = BangumiCredentialRepository.Credential
    private typealias Session = BangumiCredentialRepository.Session
    private struct WriteKey: Hashable {
        let identity: UUID
        let media: BangumiMediaID
    }

    private static let userAgent = "Ito/\(AppVersion.marketing) (https://github.com/AtiinLabs/Ito)"
    private let credentialRepository: any BangumiCredentialProviding
    private let usernameDefaults: UserDefaults
    private let session: URLSession
    private let authorities: AppNetworkAuthorityProvider?
    private var authenticationAttempt = BangumiAuthenticationAttempt()
    private var writeChains: [WriteKey: Task<Void, any Error>] = [:]
    private let usernameKey = "bangumi_username"

    init(
        credentialRepository: any BangumiCredentialProviding,
        usernameDefaults: UserDefaults,
        session: URLSession = .shared,
        authorities: AppNetworkAuthorityProvider? = nil
    ) {
        self.credentialRepository = credentialRepository
        self.usernameDefaults = usernameDefaults
        self.session = session
        self.authorities = authorities
    }

    func bootstrapCredentials() async -> BangumiCredentialRepository.BootstrapState {
        let result = await credentialRepository.bootstrap()
        await reconcileCredentials()
        return result.state
    }

    public func authenticate(using oauthManager: OAuthManager) async throws {
        throw BangumiTrackerError.tokenAuthenticationRequired
    }

    func authenticate(token: String) async throws {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw TrackerTokenError.rejected }
        authenticationAttempt.invalidate()
        let attempt = BangumiAuthenticationAttempt()
        authenticationAttempt = attempt
        do {
            let client = try client(accessToken: token, isCurrent: { attempt.isCurrent })
            let user = try await client.perform { try await $0.currentUser() }
            try validateAuthentication(attempt)
            guard user.id > 0, !user.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw BangumiTrackerError.invalidRemoteEntry
            }
            let credential = Credential(accessToken: token, username: user.username, remoteUserID: user.id)
            let identity = try await withTaskCancellationHandler {
                try await credentialRepository.persist(credential, isCurrent: { attempt.isCurrent })
            } onCancel: {
                attempt.invalidate()
            }
            try validateIdentity(identity)
            try validateAuthentication(attempt)
            await reconcileCredentials()
            try validateIdentity(identity)
            try validateAuthentication(attempt)
        } catch {
            await reconcileCredentials()
            try validateAuthentication(attempt)
            let failure = Self.sanitized(error)
            if failure as? BangumiTrackerError == .tokenRejected { throw TrackerTokenError.rejected }
            throw failure
        }
    }

    public func logout() async throws {
        authenticationAttempt.invalidate()
        authenticationAttempt = BangumiAuthenticationAttempt()
        do {
            let identity = try await credentialRepository.logout()
            await reconcileCredentials()
            try validateIdentity(identity)
            try Task.checkCancellation()
        } catch {
            await reconcileCredentials()
            throw error
        }
    }

    public func searchMedia(title: String, isAnime: Bool) async throws -> [TrackerMedia] {
        let query = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        let captured = try await capture()
        let type: BangumiSubjectType = isAnime ? .anime : .book
        let client = try client(for: captured)
        let page = try await read(captured, client: client) { try await $0.searchSubjects(query: query, type: type) }
        return try page.data.map { subject in
            guard subject.id > 0, subject.type == type else { throw BangumiTrackerError.invalidRemoteEntry }
            return Self.trackerMedia(subject)
        }
    }

    public func getMediaListEntry(mediaId: String) async throws -> TrackerMediaEntry? {
        let captured = try await capture()
        return try await entry(media: Self.mediaID(mediaId), captured: captured)
    }

    func getMediaListEntry(mediaId: String, scoreSession: TrackerScoreSession) async throws -> TrackerMediaEntry? {
        let captured = try await capture(scoreSession)
        return try await entry(media: Self.mediaID(mediaId), captured: captured)
    }

    public func updateProgress(mediaId: String, progress: Int?, status: String?) async throws {
        try await updateEntry(mediaId: mediaId, progress: progress, status: status, score: nil, scoreSession: nil)
    }

    func updateEntry(
        mediaId: String, progress: Int?, status: String?, score: Double?, scoreSession: TrackerScoreSession?
    ) async throws {
        guard score == nil else { throw TrackerScoreEditingError.unsupportedProvider }
        let media = try Self.mediaID(mediaId)
        let identity = scoreSession?.identity ?? scoreEditingIdentity
        try validateIdentity(identity)
        guard scoreSession?.format == nil else { throw TrackerScoreEditingError.scoreFormatChanged }
        let key = WriteKey(identity: identity, media: media)
        let predecessor = writeChains[key]
        let task = Task {
            _ = await predecessor?.result
            let captured = try await self.capture(TrackerScoreSession(format: nil, identity: identity))
            try await self.applyUpdate(
                media: media, progress: progress, status: status, isManual: scoreSession != nil, captured: captured
            )
        }
        writeChains[key] = task
        defer { if writeChains[key] == task { writeChains[key] = nil } }
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
        try validateIdentity(identity)
        try Task.checkCancellation()
    }

    private func entry(media: BangumiMediaID, captured: Session) async throws -> TrackerMediaEntry {
        let client = try client(for: captured)
        let snapshot = try await snapshot(media: media, captured: captured, client: client)
        try validate(captured)
        return TrackerMediaEntry(
            status: try BangumiWritePolicy.trackerStatus(for: snapshot), progress: snapshot.progress,
            score: nil, startDate: nil, finishDate: nil
        )
    }

    private enum ProgressMutation {
        case book(Int)
        case anime([Int])
    }

    private func applyUpdate(
        media: BangumiMediaID, progress: Int?, status: String?, isManual: Bool, captured: Session
    ) async throws {
        let client = try client(for: captured)
        let snapshot = try await snapshot(media: media, captured: captured, client: client)
        guard let patch = try BangumiWritePolicy.patch(
            for: snapshot, progress: progress, status: status, isManual: isManual
        ) else { return }
        let progressMutation: ProgressMutation?
        if let target = patch.progress {
            if media.subjectType == .anime {
                let episodes = try await animeEpisodes(media: media, captured: captured, client: client)
                let ids = try BangumiWritePolicy.episodesToMark(episodes, subjectID: media.id, target: target)
                guard !ids.isEmpty else { throw BangumiTrackerError.unconfirmedProgress }
                progressMutation = .anime(ids)
            } else {
                progressMutation = .book(target)
            }
        } else {
            progressMutation = nil
        }

        var stateAcknowledged = false
        var requestInFlight = false
        do {
            if let state = patch.state {
                try validate(captured)
                requestInFlight = true
                try await client.perform { try await $0.updateCollectionState(subjectID: media.id, state: state) }
                requestInFlight = false
                stateAcknowledged = true
            }
            if let progressMutation {
                try validate(captured)
                requestInFlight = true
                switch progressMutation {
                case .book(let target):
                    try await client.perform { try await $0.updateBookProgress(subjectID: media.id, progress: target) }
                case .anime(let ids):
                    try await client.perform { try await $0.markEpisodesWatched(subjectID: media.id, episodeIDs: ids) }
                }
            }
        } catch {
            try validateIdentity(captured.identity)
            if stateAcknowledged { throw BangumiTrackerError.partialUpdate }
            if requestInFlight, Self.isUnconfirmedMutation(error) { throw BangumiTrackerError.updateOutcomeUnknown }
            throw Self.sanitized(error)
        }
        try validate(captured)
        if let target = patch.progress {
            do {
                let confirmed = try await readCollection(media: media, captured: captured, client: client)
                guard confirmed.episodeProgress == target else { throw BangumiTrackerError.unconfirmedProgress }
            } catch {
                try validate(captured)
                if error as? BangumiTrackerError == .tokenRejected { throw error }
                throw BangumiTrackerError.unconfirmedProgress
            }
        }
    }

    private func snapshot(
        media: BangumiMediaID, captured: Session, client: BangumiRequestClient
    ) async throws -> BangumiEntrySnapshot {
        let subject = try await read(captured, client: client) { try await $0.subject(id: media.id) }
        guard subject.id == media.id, subject.type == media.subjectType,
              subject.episodes >= 0, subject.totalEpisodes >= 0 else { throw BangumiTrackerError.invalidRemoteEntry }
        let collection = try await readCollection(media: media, captured: captured, client: client)
        let bookTotal = subject.type == .book ? Self.chapterTotal(subject) : nil
        return BangumiEntrySnapshot(
            state: .init(collection.state), progress: collection.episodeProgress, total: bookTotal
        )
    }

    private func readCollection(
        media: BangumiMediaID, captured: Session, client: BangumiRequestClient
    ) async throws -> BangumiCollection {
        let collection = try await read(captured, client: client) {
            try await $0.collection(username: captured.credential.username, subjectID: media.id)
        }
        guard collection.subjectID == media.id, collection.subjectType == media.subjectType,
              collection.episodeProgress >= 0 else { throw BangumiTrackerError.invalidRemoteEntry }
        return collection
    }

    private func animeEpisodes(
        media: BangumiMediaID, captured: Session, client: BangumiRequestClient
    ) async throws -> [BangumiEpisodeCollection] {
        let limit = 100
        var expected: (total: Int, limit: Int)?
        var episodes: [BangumiEpisodeCollection] = []
        repeat {
            let offset = episodes.count
            let page = try await read(captured, client: client) {
                try await $0.collectionEpisodes(subjectID: media.id, limit: limit, offset: offset)
            }
            guard page.offset == offset, (1...limit).contains(page.limit),
                  page.total >= offset, page.total <= 10_000,
                  page.data.count == min(page.limit, page.total - offset),
                  expected.map({ $0.total == page.total && $0.limit == page.limit }) ?? true else {
                throw BangumiTrackerError.incompleteEpisodes
            }
            expected = (page.total, page.limit)
            episodes.append(contentsOf: page.data)
        } while episodes.count < (expected?.total ?? 0)
        return episodes
    }

    private func capture(_ context: TrackerScoreSession? = nil) async throws -> Session {
        let identity = context?.identity ?? scoreEditingIdentity
        try validateIdentity(identity)
        guard context?.format == nil else { throw TrackerScoreEditingError.scoreFormatChanged }
        do {
            let captured = try await credentialRepository.currentCredential()
            guard identity == captured.identity else { throw TrackerScoreEditingError.accountChanged }
            try validate(captured)
            return captured
        } catch {
            try validateIdentity(identity)
            try Task.checkCancellation()
            throw error
        }
    }

    private func validateAuthentication(_ attempt: BangumiAuthenticationAttempt) throws {
        guard attempt === authenticationAttempt else { throw TrackerScoreEditingError.accountChanged }
        try Task.checkCancellation()
    }

    private func validateIdentity(_ expected: UUID) throws {
        guard scoreEditingIdentity == expected else { throw TrackerScoreEditingError.accountChanged }
    }

    private func validate(_ captured: Session) throws {
        try validateIdentity(captured.identity)
        try Task.checkCancellation()
    }

    private func read<Value: Sendable>(
        _ captured: Session,
        client: BangumiRequestClient,
        operation: @Sendable (BangumiClient) async throws -> Value
    ) async throws -> Value {
        try validate(captured)
        do {
            let value = try await client.perform(operation)
            try validate(captured)
            return value
        } catch {
            try validate(captured)
            throw Self.sanitized(error)
        }
    }

    private func reconcileCredentials() async {
        guard let presentation = await credentialRepository.currentPresentation(),
              presentation.identity == scoreEditingIdentity else { return }
        credentialBootstrapState = presentation.state
        publish(presentation.credential)
    }

    private func publish(_ credential: Credential?) {
        isSignedIn = credential != nil
        username = credential?.username
        usernameDefaults.set(username, forKey: usernameKey)
    }

    private static func sanitized(_ error: any Error) -> any Error {
        switch error as? BangumiAPIError {
        case .invalidAccessToken, .httpStatus(401), .httpStatus(403), .unexpectedStatus(401), .unexpectedStatus(403):
            BangumiTrackerError.tokenRejected
        case .collectionUnavailable, .unexpectedStatus(404):
            BangumiTrackerError.collectionUnavailable
        case .malformedResponse:
            BangumiTrackerError.invalidRemoteEntry
        default:
            error
        }
    }

    private static func isUnconfirmedMutation(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        switch error as? BangumiAPIError {
        case .mutationOutcomeUnknown, .transportFailure:
            return true
        case .unexpectedStatus(let status):
            return (200..<400).contains(status) || status >= 500
        default:
            return false
        }
    }

    private static func mediaID(_ rawValue: String) throws -> BangumiMediaID {
        guard let id = BangumiMediaID(rawValue: rawValue) else { throw BangumiTrackerError.invalidMediaID }
        return id
    }

    private static func trackerMedia(_ subject: BangumiSubject) -> TrackerMedia {
        let title = subject.nameCN.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? subject.name : subject.nameCN
        let anime = subject.type == .anime
        return TrackerMedia(
            id: BangumiMediaID(id: subject.id, subjectType: subject.type).rawValue,
            title: title, titleRomaji: subject.name == title ? nil : subject.name,
            coverImage: (subject.images.large ?? subject.images.medium)?.absoluteString,
            format: nil,
            episodes: anime && subject.episodes > 0 ? subject.episodes : nil,
            chapters: anime ? nil : Self.chapterTotal(subject)
        )
    }

    private static func chapterTotal(_ subject: BangumiSubject) -> Int? {
        let count = subject.episodes > 0 ? subject.episodes : subject.totalEpisodes
        return count > 0 ? count : nil
    }

    private func client(for captured: Session) throws -> BangumiRequestClient {
        let identity = captured.identity
        return try client(accessToken: captured.credential.accessToken, isCurrent: { [scoreIdentity] in
            scoreIdentity.current == identity
        })
    }

    private func client(
        accessToken: String, isCurrent: @escaping @Sendable () -> Bool
    ) throws -> BangumiRequestClient {
        let gate = BangumiRequestGate(authorities: authorities, isCurrent: isCurrent)
        let transport: BangumiClient.Transport = { [session] request in
            guard let url = request.url, url.scheme == "https", url.host == "api.bgm.tv",
                  url.port == nil || url.port == 443, url.user == nil, url.password == nil else {
                throw BangumiAPIError.invalidInput
            }
            var request = request
            request.httpShouldHandleCookies = false
            request.cachePolicy = .reloadIgnoringLocalCacheData
            try gate.admit()
            let (data, response) = try await session.data(for: request, delegate: gate)
            guard let http = response as? HTTPURLResponse, http.url == url else {
                throw BangumiAPIError.invalidResponse
            }
            return (data, http)
        }
        let sdk = try BangumiClient(userAgent: Self.userAgent, accessToken: { accessToken }, transport: transport)
        return BangumiRequestClient(sdk: sdk, gate: gate)
    }
}
