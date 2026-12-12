import Combine
import Foundation
import GRDB
import ito_runner
import mal
import MangaBakaSDK
import OSLog

@MainActor
public final class TrackerManager: ObservableObject {
    enum CredentialBootstrapState: Equatable {
        case notStarted
        case inFlight
        case ready
        case retryableProtectedDataFailure
        case recoverableVerificationFailure
        case conflict
        case permanentFailure
    }

    @Published private var trackerMappings: [MediaIdentity: [String: String]] = [:]
    /// AniList's credential state; kept as the overall state for existing consumers.
    @Published private(set) var credentialBootstrapState: CredentialBootstrapState = .notStarted
    @Published private(set) var malCredentialBootstrapState: CredentialBootstrapState = .notStarted
    @Published private(set) var mangaBakaCredentialBootstrapState: CredentialBootstrapState = .notStarted
    var bangumiCredentialBootstrapState: CredentialBootstrapState {
        switch bangumiTracker.credentialBootstrapState {
        case .notStarted: .notStarted
        case .ready: .ready
        case .retryableProtectedDataFailure: .retryableProtectedDataFailure
        case .permanentFailure: .permanentFailure
        }
    }

    public let providers: [any TrackerProvider]

    private let dbPool: DatabasePool
    private let anilistTracker: AnilistTracker
    private let malTracker: MALTracker
    private let mangaBakaTracker: MangaBakaTracker
    private let bangumiTracker: BangumiTracker
    private var credentialBootstrapTask: Task<AniListCredentialRepository.BootstrapOutcome, any Error>?
    private var malBootstrapTask: Task<MALCredentialRepository.BootstrapState, Never>?
    private var mangaBakaBootstrapTask: Task<MangaBakaCredentialRepository.BootstrapState, Never>?
    private var bangumiBootstrapTask: Task<BangumiCredentialRepository.BootstrapState, Never>?

    init(
        dbPool: DatabasePool,
        credentialStore: any TrackerCredentialStoring,
        malCredentialStore: any TrackerCredentialStoring,
        mangaBakaCredentialStore: any TrackerCredentialStoring,
        legacyTokenStore: any LegacyTokenStoring,
        usernameDefaults: UserDefaults,
        backgroundExecution: BackgroundExecution = .none,
        malSession: URLSession? = nil,
        mangaBakaSession: URLSession? = nil,
        networkContexts: PluginNetworkContexts? = nil,
        bangumiCredentialStore: (any TrackerCredentialStoring)? = nil,
        bangumiSession: URLSession? = nil
    ) {
        self.dbPool = dbPool
        // Each provider owns its credentials; all share the runtime's network policy.
        let authorities = AppNetworkAuthorityProvider()
        let gatedSession: URLSession
        if let networkContexts {
            authorities.set(networkContexts)
            gatedSession = PolicyRedirectDelegate.session(authorities: authorities, purpose: .trackerWrite)
        } else {
            gatedSession = .shared
        }
        let malSession = malSession ?? gatedSession
        let mangaBakaSession = mangaBakaSession ?? gatedSession
        let credentialRepository = AniListCredentialRepository(
            secureStore: credentialStore,
            legacyStore: legacyTokenStore
        )
        let tracker = AnilistTracker(
            credentialRepository: credentialRepository,
            usernameDefaults: usernameDefaults,
            session: gatedSession,
            authorities: authorities
        )
        let malOAuth = MALOAuth(clientID: MALTracker.clientID, session: malSession)
        let malTracker = MALTracker(
            credentialRepository: MALCredentialRepository(
                store: malCredentialStore,
                refresher: PolicyMALTokenRefresher(inner: malOAuth, authorities: authorities),
                backgroundExecution: backgroundExecution
            ),
            oauth: malOAuth,
            usernameDefaults: usernameDefaults,
            session: malSession,
            authorities: authorities
        )
        anilistTracker = tracker
        self.malTracker = malTracker
        let mangaBakaOAuth = MangaBakaOAuth(
            clientID: MangaBakaTracker.clientID,
            redirectURI: MangaBakaTracker.redirectURI,
            session: mangaBakaSession
        )
        mangaBakaTracker = MangaBakaTracker(
            credentialRepository: MangaBakaCredentialRepository(
                store: mangaBakaCredentialStore,
                refresher: PolicyMangaBakaTokenRefresher(inner: mangaBakaOAuth, authorities: authorities),
                backgroundExecution: backgroundExecution
            ),
            oauth: mangaBakaOAuth,
            usernameDefaults: usernameDefaults,
            session: mangaBakaSession,
            authorities: authorities
        )
        bangumiTracker = BangumiTracker(
            credentialRepository: BangumiCredentialRepository(store: bangumiCredentialStore ?? credentialStore),
            usernameDefaults: usernameDefaults,
            session: bangumiSession ?? gatedSession,
            authorities: authorities
        )
        providers = [tracker, malTracker, mangaBakaTracker, bangumiTracker]
    }

    func reload() async throws {
        let records = try await dbPool.read { db in
            try TrackerLinkRecord.fetchAll(db)
        }
        trackerMappings = Dictionary(grouping: records) {
            MediaIdentity(pluginId: $0.pluginId, canonicalMediaId: $0.canonicalMediaId, mediaKind: $0.mediaKind)
        }.mapValues { Dictionary(uniqueKeysWithValues: $0.map { ($0.providerId, $0.remoteMediaId) }) }
    }

    /// Loads every provider's saved credentials. Providers load independently, so a failure in
    /// one never blocks another.
    func bootstrapCredentials() async {
        async let anilist: Void = bootstrapAniListCredentials()
        async let mal: Void = bootstrapMALCredentials()
        async let mangaBaka: Void = bootstrapMangaBakaCredentials()
        async let bangumi: Void = bootstrapBangumiCredentials()
        _ = await (anilist, mal, mangaBaka, bangumi)
    }

    func credentialBootstrapState(for providerID: String) -> CredentialBootstrapState {
        switch providerID {
        case malTracker.identifier: malCredentialBootstrapState
        case mangaBakaTracker.identifier: mangaBakaCredentialBootstrapState
        case bangumiTracker.identifier: bangumiCredentialBootstrapState
        default: credentialBootstrapState
        }
    }

    private func bootstrapAniListCredentials() async {
        switch credentialBootstrapState {
        case .ready, .conflict, .permanentFailure:
            return
        case .notStarted, .inFlight, .retryableProtectedDataFailure, .recoverableVerificationFailure:
            break
        }
        if let credentialBootstrapTask {
            await finishBootstrap(credentialBootstrapTask)
            return
        }
        credentialBootstrapState = .inFlight
        let task = Task { try await anilistTracker.bootstrapCredentials() }
        credentialBootstrapTask = task
        await finishBootstrap(task)
    }

    private func bootstrapMALCredentials() async {
        // `.ready` still runs: it flushes a refreshed token the Keychain could not take yet.
        let task = malBootstrapTask ?? Task { await malTracker.bootstrapCredentials() }
        malBootstrapTask = task
        if malCredentialBootstrapState != .ready {
            malCredentialBootstrapState = .inFlight
        }
        let state = await task.value
        malBootstrapTask = nil
        malCredentialBootstrapState = switch state {
        case .notStarted: .notStarted
        case .ready: .ready
        case .retryableProtectedDataFailure: .retryableProtectedDataFailure
        }
    }

    private func bootstrapMangaBakaCredentials() async {
        let task = mangaBakaBootstrapTask ?? Task { await mangaBakaTracker.bootstrapCredentials() }
        mangaBakaBootstrapTask = task
        if mangaBakaCredentialBootstrapState != .ready {
            mangaBakaCredentialBootstrapState = .inFlight
        }
        let state = await task.value
        mangaBakaBootstrapTask = nil
        mangaBakaCredentialBootstrapState = switch state {
        case .notStarted: .notStarted
        case .ready: .ready
        case .retryableProtectedDataFailure: .retryableProtectedDataFailure
        }
    }

    private func bootstrapBangumiCredentials() async {
        let task = bangumiBootstrapTask ?? Task { await bangumiTracker.bootstrapCredentials() }
        bangumiBootstrapTask = task
        _ = await task.value
        bangumiBootstrapTask = nil
    }

    private func finishBootstrap(
        _ task: Task<AniListCredentialRepository.BootstrapOutcome, any Error>
    ) async {
        do {
            credentialBootstrapState = CredentialBootstrapState(try await task.value.state)
        } catch {
            credentialBootstrapState = .permanentFailure
        }
        credentialBootstrapTask = nil
    }

    public func link(
        media: MediaIdentity,
        providerId: String,
        remoteMediaId: String
    ) async throws {
        try await persistLink(media: media, providerId: providerId, remoteMediaId: remoteMediaId, guardIdentity: nil)
    }

    func link(
        media: MediaIdentity,
        providerId: String,
        remoteMediaId: String,
        scoreSession: TrackerScoreSession?
    ) async throws {
        let guardIdentity: (TrackerScoreIdentity, UUID)?
        if let scoreSession {
            guard let provider = providers.first(where: { $0.identifier == providerId }) as? any TrackerSessionEditing else {
                throw TrackerScoreEditingError.unsupportedProvider
            }
            guardIdentity = (provider.scoreIdentity, scoreSession.identity)
        } else {
            guardIdentity = nil
        }
        try await persistLink(
            media: media, providerId: providerId, remoteMediaId: remoteMediaId, guardIdentity: guardIdentity
        )
    }

    private func persistLink(
        media: MediaIdentity,
        providerId: String,
        remoteMediaId: String,
        guardIdentity: (TrackerScoreIdentity, UUID)?
    ) async throws {
        let record = TrackerLinkRecord(
            pluginId: media.pluginId,
            canonicalMediaId: media.canonicalMediaId,
            mediaKind: media.mediaKind,
            providerId: providerId,
            remoteMediaId: remoteMediaId,
            updatedAt: Date(),
            provenance: .runtime
        )
        try await dbPool.writeWithoutTransaction { db in
            let commit = {
                try db.inTransaction {
                    try record.save(db)
                    return .commit
                }
            }
            if let (authority, expected) = guardIdentity {
                try authority.withCurrentIdentity(expected, operation: commit)
            } else {
                try commit()
            }
        }
        trackerMappings[media, default: [:]][providerId] = remoteMediaId
    }

    public func unlink(media: MediaIdentity, providerId: String) async throws {
        _ = try await dbPool.write { db in
            try TrackerLinkRecord
                .filter(Column("pluginId") == media.pluginId)
                .filter(Column("canonicalMediaId") == media.canonicalMediaId)
                .filter(Column("mediaKind") == media.mediaKind.rawValue)
                .filter(Column("providerId") == providerId)
                .deleteAll(db)
        }
        trackerMappings[media]?.removeValue(forKey: providerId)
        if trackerMappings[media]?.isEmpty == true {
            trackerMappings.removeValue(forKey: media)
        }
    }

    public func trackerId(for media: MediaIdentity, providerId: String) -> String? {
        trackerMappings[media]?[providerId]
    }

    /// Every series' tracker links, provider to remote id; emits the current links on subscription.
    var trackerLinksPublisher: AnyPublisher<[MediaIdentity: [String: String]], Never> {
        $trackerMappings.eraseToAnyPublisher()
    }

    /// Whether the media is linked to a tracker the user is signed in to. Links to signed-out trackers do not count.
    public func hasAuthenticatedLink(for media: MediaIdentity) -> Bool {
        authenticatedProviders.contains { trackerMappings[media]?[$0.identifier] != nil }
    }

    public var authenticatedProviders: [any TrackerProvider] {
        providers.filter(\.isAuthenticated)
    }

    /// Automatic progress writes have no durable retry queue; each invocation reports only to diagnostics.
    /// The continuation policy is checked before each provider attempt, not during an in-flight request.
    public func updateProgress(
        media: MediaIdentity,
        progress: Int,
        shouldContinue: @MainActor () -> Bool = { true }
    ) async {
        await Self.dispatchProgress(
            progress: progress,
            mappings: trackerMappings[media] ?? [:],
            providers: authenticatedProviders,
            shouldContinue: shouldContinue
        )
    }

    static func dispatchProgress(
        progress: Int,
        mappings: [String: String],
        providers: [any TrackerProvider],
        shouldContinue: @MainActor () -> Bool
    ) async {
        for provider in providers {
            guard let remoteMediaId = mappings[provider.identifier] else { continue }
            guard !Task.isCancelled, shouldContinue() else { return }
            do {
                try await provider.updateProgress(mediaId: remoteMediaId, progress: progress, status: nil)
            } catch {
                if error is HostNetworkPolicyOutcome {
                    AppLogger.auth.info("Tracker progress update deferred by network policy.")
                } else {
                    AppLogger.auth.error("Tracker progress update was not acknowledged.")
                }
            }
        }
    }
}

private extension TrackerManager.CredentialBootstrapState {
    init(_ state: AniListCredentialRepository.BootstrapState) {
        switch state {
        case .notStarted: self = .notStarted
        case .ready: self = .ready
        case .retryableProtectedDataFailure: self = .retryableProtectedDataFailure
        case .recoverableVerificationFailure: self = .recoverableVerificationFailure
        case .conflict: self = .conflict
        case .permanentFailure: self = .permanentFailure
        }
    }
}
