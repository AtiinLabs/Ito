import BangumiSDK
import Combine
import Foundation
import UIKit

struct TrackerProviderPresentation: Identifiable, Equatable {
    let identifier: String
    let name: String
    let isAuthenticated: Bool
    let username: String?
    var credentialState: TrackerSettingsCredentialState = .ready
    /// Whether the tracker lists anime; others are offered for manga and novels only.
    var tracksAnime = true
    /// Where the user creates a sign-in token, for trackers without OAuth sign-in; `nil` otherwise.
    var tokenCreationURL: URL?
    var supportsOAuthAuthentication = true

    var id: String { identifier }
}

enum TrackerSettingsCredentialState: Equatable {
    case loading
    case deferred
    case ready
    case unavailable

    init(_ bootstrapState: TrackerManager.CredentialBootstrapState) {
        switch bootstrapState {
        case .notStarted, .inFlight:
            self = .loading
        case .retryableProtectedDataFailure:
            self = .deferred
        case .ready, .conflict:
            self = .ready
        case .recoverableVerificationFailure, .permanentFailure:
            self = .unavailable
        }
    }
}

struct TrackerSettingsAuthoritativeState: Equatable {
    let credentialState: TrackerSettingsCredentialState
    let providers: [TrackerProviderPresentation]
}

enum TrackingServiceError: Error, Equatable {
    case providerUnavailable
    case unavailable
}

@MainActor
protocol TrackerSettingsServicing: AnyObject {
    var settingsState: TrackerSettingsAuthoritativeState { get }
    var settingsStatePublisher: AnyPublisher<TrackerSettingsAuthoritativeState, Never> { get }

    func authenticate(providerID: String) async throws
    /// Signs in to a tracker that uses tokens. Throws `TrackerTokenError.rejected` when the tracker
    /// does not accept the token.
    func authenticate(providerID: String, token: String) async throws
    func logout(providerID: String) async throws
    func refreshSettingsState()
}

@MainActor
protocol TrackerOAuthAuthenticating: AnyObject {
    func authenticate(provider: any TrackerProvider) async throws
}

@MainActor
protocol TrackerSheetServicing: AnyObject {
    var sheetStatePublisher: AnyPublisher<Void, Never> { get }
    func authenticatedProviders() -> [TrackerProviderPresentation]
    func hasAuthenticatedLink(for media: MediaIdentity) -> Bool
    func remoteMediaID(for media: MediaIdentity, providerID: String) -> String?
    func refreshState() async throws
}

@MainActor
protocol TrackerSearchServicing: AnyObject {
    func searchMedia(
        providerID: String,
        title: String,
        isAnime: Bool
    ) async throws -> [TrackerMedia]
}

@MainActor
protocol TrackerDetailsServicing: AnyObject {
    func getMediaListEntry(
        providerID: String,
        mediaID: String
    ) async throws -> TrackerMediaEntry?

    func getScoreFormat(providerID: String) async throws -> TrackerScoreSession?
    func validateScoreSession(providerID: String, scoreSession: TrackerScoreSession) throws
    func getScoredMediaListEntry(
        providerID: String, mediaID: String, scoreSession: TrackerScoreSession
    ) async throws -> TrackerMediaEntry?

    func updateEntry(
        providerID: String,
        mediaID: String,
        progress: Int?,
        status: String?,
        score: Double?,
        scoreSession: TrackerScoreSession?
    ) async throws
}

@MainActor
protocol TrackerLinkPersisting: AnyObject {
    func remoteMediaID(for media: MediaIdentity, providerID: String) -> String?

    func link(
        media: MediaIdentity,
        providerID: String,
        remoteMediaID: String,
        scoreSession: TrackerScoreSession?
    ) async throws

    func unlink(media: MediaIdentity, providerID: String) async throws
}

@MainActor
protocol TrackerSettingsPreferenceStoring: AnyObject {
    var autoSyncTrackersToLocal: Bool { get }
    func setAutoSyncTrackersToLocal(_ value: Bool) async throws
}

@MainActor
protocol TrackerLocalProgressReading: AnyObject {
    func readProgress(for media: MediaIdentity) -> Set<Float>
}

@MainActor
protocol TrackerExternalURLOpening: AnyObject {
    func open(providerID: String, media: TrackerMedia) async throws
}

enum TrackingMessage: Equatable {
    case preferencePersistenceFailed
    case remoteUpdateFailed
    case linkPersistenceFailed
    case unlinkFailed
    case externalURLOpenFailed
}

@MainActor
protocol TrackingMessagePresenting: AnyObject {
    func present(_ message: TrackingMessage)
}

@MainActor
final class AppMessageTrackingPresenter: TrackingMessagePresenting {
    private let messageCenter: AppMessageCenter

    init(messageCenter: AppMessageCenter) {
        self.messageCenter = messageCenter
    }

    func present(_ message: TrackingMessage) {
        switch message {
        case .preferencePersistenceFailed:
            messageCenter.publish(.trackingPreferencePersistenceFailed)
        case .remoteUpdateFailed:
            messageCenter.publish(.trackingRemoteUpdateFailed)
        case .linkPersistenceFailed:
            messageCenter.publish(.trackingLinkPersistenceFailed)
        case .unlinkFailed:
            messageCenter.publish(.trackingUnlinkFailed)
        case .externalURLOpenFailed:
            messageCenter.publish(.trackingExternalPageOpenFailed)
        }
    }
}

@MainActor
final class NoopTrackingMessagePresenter: TrackingMessagePresenting {
    func present(_ message: TrackingMessage) {
        _ = message
    }
}

extension AppSettingsStore: TrackerSettingsPreferenceStoring {
    func setAutoSyncTrackersToLocal(_ value: Bool) async throws {
        try await set(value, for: AppPreferenceCatalog.autoSyncTrackersToLocal)
    }
}

extension ReadProgressManager: TrackerLocalProgressReading {
    func readProgress(for media: MediaIdentity) -> Set<Float> {
        readChapterNumbers(for: media)
    }
}

extension OAuthManager: TrackerOAuthAuthenticating {
    func authenticate(provider: any TrackerProvider) async throws {
        try await provider.authenticate(using: self)
    }
}

@MainActor
final class TrackerProviderService:
    TrackerSettingsServicing,
    TrackerSheetServicing,
    TrackerSearchServicing,
    TrackerDetailsServicing,
    TrackerLinkPersisting {
    private let trackerManager: TrackerManager
    private let oauthAuthenticator: any TrackerOAuthAuthenticating
    private let stateSubject: CurrentValueSubject<TrackerSettingsAuthoritativeState, Never>
    private let sheetStateSubject = PassthroughSubject<Void, Never>()
    private var cancellables = Set<AnyCancellable>()

    init(
        trackerManager: TrackerManager,
        oauthAuthenticator: any TrackerOAuthAuthenticating
    ) {
        self.trackerManager = trackerManager
        self.oauthAuthenticator = oauthAuthenticator
        stateSubject = CurrentValueSubject(Self.makeSettingsState(from: trackerManager))

        trackerManager.objectWillChange
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    await Task.yield()
                    self?.publishSettingsState()
                    self?.sheetStateSubject.send()
                }
            }
            .store(in: &cancellables)

        for provider in trackerManager.providers {
            observeSettingsChanges(from: provider)
        }
    }

    var settingsState: TrackerSettingsAuthoritativeState {
        Self.makeSettingsState(from: trackerManager)
    }

    var settingsStatePublisher: AnyPublisher<TrackerSettingsAuthoritativeState, Never> {
        stateSubject.eraseToAnyPublisher()
    }

    var sheetStatePublisher: AnyPublisher<Void, Never> {
        sheetStateSubject.eraseToAnyPublisher()
    }

    func authenticate(providerID: String) async throws {
        let provider = try provider(for: providerID)
        try await oauthAuthenticator.authenticate(provider: provider)
        publishSettingsState()
    }

    func authenticate(providerID: String, token: String) async throws {
        guard let provider = try provider(for: providerID) as? any TrackerTokenAuthenticating else {
            throw TrackingServiceError.providerUnavailable
        }
        try await provider.authenticate(token: token)
        publishSettingsState()
    }

    func logout(providerID: String) async throws {
        let provider = try provider(for: providerID)
        try await provider.logout()
        publishSettingsState()
    }

    func refreshSettingsState() {
        publishSettingsState()
    }

    func authenticatedProviders() -> [TrackerProviderPresentation] {
        trackerManager.authenticatedProviders.map { Self.presentation(for: $0) }
    }

    func hasAuthenticatedLink(for media: MediaIdentity) -> Bool {
        trackerManager.hasAuthenticatedLink(for: media)
    }

    func remoteMediaID(for media: MediaIdentity, providerID: String) -> String? {
        trackerManager.trackerId(for: media, providerId: providerID)
    }

    func refreshState() async throws {
        try await trackerManager.reload()
        publishSettingsState()
    }

    func searchMedia(
        providerID: String,
        title: String,
        isAnime: Bool
    ) async throws -> [TrackerMedia] {
        try await provider(for: providerID).searchMedia(title: title, isAnime: isAnime)
    }

    func getMediaListEntry(
        providerID: String,
        mediaID: String
    ) async throws -> TrackerMediaEntry? {
        try await provider(for: providerID).getMediaListEntry(mediaId: mediaID)
    }

    func getScoreFormat(providerID: String) async throws -> TrackerScoreSession? {
        let provider = try provider(for: providerID)
        guard let editing = provider as? any TrackerSessionEditing else { return nil }
        let identity = editing.scoreEditingIdentity
        let format = try await (provider as? any TrackerScoreEditing)?.getScoreFormat()
        guard editing.scoreEditingIdentity == identity else { throw TrackerScoreEditingError.accountChanged }
        return TrackerScoreSession(format: format, identity: identity)
    }

    func validateScoreSession(providerID: String, scoreSession: TrackerScoreSession) throws {
        guard let editing = try provider(for: providerID) as? any TrackerSessionEditing else {
            throw TrackerScoreEditingError.unsupportedProvider
        }
        guard editing.scoreEditingIdentity == scoreSession.identity else {
            throw TrackerScoreEditingError.accountChanged
        }
    }

    func getScoredMediaListEntry(
        providerID: String, mediaID: String, scoreSession: TrackerScoreSession
    ) async throws -> TrackerMediaEntry? {
        guard let editing = try provider(for: providerID) as? any TrackerSessionEditing else {
            throw TrackerScoreEditingError.unsupportedProvider
        }
        return try await editing.getMediaListEntry(mediaId: mediaID, scoreSession: scoreSession)
    }

    func updateEntry(
        providerID: String,
        mediaID: String,
        progress: Int?,
        status: String?,
        score: Double?,
        scoreSession: TrackerScoreSession?
    ) async throws {
        let provider = try provider(for: providerID)
        if score != nil, !(provider is any TrackerScoreEditing) {
            throw TrackerScoreEditingError.unsupportedProvider
        }
        if score != nil || scoreSession != nil {
            guard let editing = provider as? any TrackerSessionEditing else {
                throw TrackerScoreEditingError.unsupportedProvider
            }
            try await editing.updateEntry(
                mediaId: mediaID, progress: progress, status: status, score: score, scoreSession: scoreSession
            )
        } else {
            try await provider.updateProgress(mediaId: mediaID, progress: progress, status: status)
        }
    }

    func link(
        media: MediaIdentity,
        providerID: String,
        remoteMediaID: String,
        scoreSession: TrackerScoreSession?
    ) async throws {
        try await trackerManager.link(
            media: media,
            providerId: providerID,
            remoteMediaId: remoteMediaID,
            scoreSession: scoreSession
        )
    }

    func unlink(media: MediaIdentity, providerID: String) async throws {
        try await trackerManager.unlink(media: media, providerId: providerID)
    }

    private func provider(for identifier: String) throws -> any TrackerProvider {
        guard let provider = trackerManager.providers.first(where: { $0.identifier == identifier }) else {
            throw TrackingServiceError.providerUnavailable
        }
        return provider
    }

    private func observeSettingsChanges<Provider: TrackerProvider>(
        from provider: Provider
    ) {
        provider.objectWillChange
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    await Task.yield()
                    self?.publishSettingsState()
                    self?.sheetStateSubject.send()
                }
            }
            .store(in: &cancellables)
    }

    private func publishSettingsState() {
        let state = Self.makeSettingsState(from: trackerManager)
        guard stateSubject.value != state else { return }
        stateSubject.send(state)
    }

    private static func makeSettingsState(
        from trackerManager: TrackerManager
    ) -> TrackerSettingsAuthoritativeState {
        TrackerSettingsAuthoritativeState(
            credentialState: TrackerSettingsCredentialState(
                trackerManager.credentialBootstrapState
            ),
            providers: trackerManager.providers.map {
                presentation(for: $0, credentialState: TrackerSettingsCredentialState(
                    trackerManager.credentialBootstrapState(for: $0.identifier)
                ))
            }
        )
    }

    private static func presentation(
        for provider: any TrackerProvider,
        credentialState: TrackerSettingsCredentialState = .ready
    ) -> TrackerProviderPresentation {
        TrackerProviderPresentation(
            identifier: provider.identifier,
            name: provider.name,
            isAuthenticated: provider.isAuthenticated,
            username: provider.username,
            credentialState: credentialState,
            tracksAnime: provider.tracksAnime,
            tokenCreationURL: (provider as? any TrackerTokenAuthenticating)?.tokenCreationURL,
            supportsOAuthAuthentication: provider.supportsOAuthAuthentication
        )
    }
}

@MainActor
protocol TrackerApplicationURLOpening: AnyObject {
    func open(_ url: URL) async throws
}

@MainActor
final class SystemTrackerApplicationURLOpener: TrackerApplicationURLOpening {
    func open(_ url: URL) async throws {
        guard UIApplication.shared.canOpenURL(url) else {
            throw TrackingServiceError.unavailable
        }
        let opened = await withCheckedContinuation { continuation in
            UIApplication.shared.open(url, options: [:]) { opened in
                continuation.resume(returning: opened)
            }
        }
        guard opened else { throw TrackingServiceError.unavailable }
    }
}

@MainActor
final class TrackerExternalURLOpener: TrackerExternalURLOpening {
    private let applicationOpener: any TrackerApplicationURLOpening

    init(applicationOpener: any TrackerApplicationURLOpening) {
        self.applicationOpener = applicationOpener
    }

    func open(providerID: String, media: TrackerMedia) async throws {
        guard let url = Self.url(providerID: providerID, media: media) else {
            throw TrackingServiceError.providerUnavailable
        }
        try await applicationOpener.open(url)
    }

    static func url(providerID: String, media: TrackerMedia) -> URL? {
        switch providerID {
        case "anilist":
            let kind = media.isReadingFormat ? "manga" : "anime"
            return URL(string: "https://anilist.co/\(kind)/\(media.id)")
        case MALCredentialRepository.providerID:
            guard let id = MALMediaID(rawValue: media.id) else { return nil }
            return URL(string: "https://myanimelist.net/\(id.kind.rawValue)/\(id.id)")
        case MangaBakaCredentialRepository.providerID:
            guard let id = Int(media.id), id > 0 else { return nil }
            return URL(string: "https://mangabaka.org/manga/\(id)")
        case BangumiCredentialRepository.providerID:
            guard let id = BangumiMediaID(rawValue: media.id) else { return nil }
            return URL(string: "https://bgm.tv/subject/\(id.id)")
        default:
            return nil
        }
    }
}

@MainActor
final class UnavailableTrackingService:
    TrackerSettingsServicing,
    TrackerSheetServicing,
    TrackerSearchServicing,
    TrackerDetailsServicing,
    TrackerLinkPersisting {
    private let subject = CurrentValueSubject<TrackerSettingsAuthoritativeState, Never>(
        .init(credentialState: .unavailable, providers: [])
    )

    var settingsState: TrackerSettingsAuthoritativeState { subject.value }

    var settingsStatePublisher: AnyPublisher<TrackerSettingsAuthoritativeState, Never> {
        subject.eraseToAnyPublisher()
    }

    var sheetStatePublisher: AnyPublisher<Void, Never> {
        Empty().eraseToAnyPublisher()
    }

    func authenticate(providerID: String) async throws {
        _ = providerID
        throw TrackingServiceError.unavailable
    }

    func authenticate(providerID: String, token: String) async throws {
        _ = providerID
        _ = token
        throw TrackingServiceError.unavailable
    }

    func logout(providerID: String) async throws {
        _ = providerID
        throw TrackingServiceError.unavailable
    }

    func refreshSettingsState() {}

    func authenticatedProviders() -> [TrackerProviderPresentation] { [] }

    func hasAuthenticatedLink(for media: MediaIdentity) -> Bool {
        _ = media
        return false
    }

    func remoteMediaID(for media: MediaIdentity, providerID: String) -> String? {
        _ = media
        _ = providerID
        return nil
    }

    func refreshState() async throws {
        throw TrackingServiceError.unavailable
    }

    func searchMedia(
        providerID: String,
        title: String,
        isAnime: Bool
    ) async throws -> [TrackerMedia] {
        _ = providerID
        _ = title
        _ = isAnime
        throw TrackingServiceError.unavailable
    }

    func getMediaListEntry(
        providerID: String,
        mediaID: String
    ) async throws -> TrackerMediaEntry? {
        _ = providerID
        _ = mediaID
        throw TrackingServiceError.unavailable
    }

    func getScoreFormat(providerID: String) async throws -> TrackerScoreSession? {
        throw TrackingServiceError.unavailable
    }

    func validateScoreSession(providerID: String, scoreSession: TrackerScoreSession) throws {
        throw TrackingServiceError.unavailable
    }

    func getScoredMediaListEntry(
        providerID: String, mediaID: String, scoreSession: TrackerScoreSession
    ) async throws -> TrackerMediaEntry? {
        throw TrackingServiceError.unavailable
    }

    func updateEntry(
        providerID: String,
        mediaID: String,
        progress: Int?,
        status: String?,
        score: Double?,
        scoreSession: TrackerScoreSession?
    ) async throws {
        throw TrackingServiceError.unavailable
    }

    func link(
        media: MediaIdentity,
        providerID: String,
        remoteMediaID: String,
        scoreSession: TrackerScoreSession?
    ) async throws {
        _ = media
        _ = providerID
        _ = remoteMediaID
        _ = scoreSession
        throw TrackingServiceError.unavailable
    }

    func unlink(media: MediaIdentity, providerID: String) async throws {
        _ = media
        _ = providerID
        throw TrackingServiceError.unavailable
    }
}

@MainActor
final class UnavailableTrackingPreferenceStore: TrackerSettingsPreferenceStoring {
    var autoSyncTrackersToLocal = AppPreferenceCatalog.autoSyncTrackersToLocal.defaultValue

    func setAutoSyncTrackersToLocal(_ value: Bool) async throws {
        _ = value
        throw TrackingServiceError.unavailable
    }
}

@MainActor
final class UnavailableTrackerLocalProgressReader: TrackerLocalProgressReading {
    func readProgress(for media: MediaIdentity) -> Set<Float> {
        _ = media
        return []
    }
}

@MainActor
final class UnavailableTrackerExternalURLOpener: TrackerExternalURLOpening {
    func open(providerID: String, media: TrackerMedia) async throws {
        _ = providerID
        _ = media
        throw TrackingServiceError.unavailable
    }
}

@MainActor
struct PreparedTrackingDependencies {
    let settingsService: any TrackerSettingsServicing
    let sheetService: any TrackerSheetServicing
    let searchService: any TrackerSearchServicing
    let detailsService: any TrackerDetailsServicing
    let linkStore: any TrackerLinkPersisting
    let settingsStore: any TrackerSettingsPreferenceStoring
    let localProgressReader: any TrackerLocalProgressReading
    let externalURLOpener: any TrackerExternalURLOpening

    static func production(
        trackerManager: TrackerManager,
        settingsStore: AppSettingsStore,
        readProgressManager: ReadProgressManager,
        oauthAuthenticator: any TrackerOAuthAuthenticating = OAuthManager.shared,
        applicationURLOpener: any TrackerApplicationURLOpening =
            SystemTrackerApplicationURLOpener()
    ) -> Self {
        let providerService = TrackerProviderService(
            trackerManager: trackerManager,
            oauthAuthenticator: oauthAuthenticator
        )
        return Self(
            settingsService: providerService,
            sheetService: providerService,
            searchService: providerService,
            detailsService: providerService,
            linkStore: providerService,
            settingsStore: settingsStore,
            localProgressReader: readProgressManager,
            externalURLOpener: TrackerExternalURLOpener(
                applicationOpener: applicationURLOpener
            )
        )
    }

    static func unavailable() -> Self {
        let service = UnavailableTrackingService()
        return Self(
            settingsService: service,
            sheetService: service,
            searchService: service,
            detailsService: service,
            linkStore: service,
            settingsStore: UnavailableTrackingPreferenceStore(),
            localProgressReader: UnavailableTrackerLocalProgressReader(),
            externalURLOpener: UnavailableTrackerExternalURLOpener()
        )
    }
}

extension TrackerMedia {
    var isReadingFormat: Bool {
        if let malID = MALMediaID(rawValue: id) {
            return malID.kind == .manga
        }
        if let bangumiID = BangumiMediaID(rawValue: id) {
            return bangumiID.subjectType == .book
        }
        // Fall back to format metadata for providers whose IDs do not carry a media kind.
        return ["MANGA", "NOVEL", "ONE_SHOT", "MANHWA", "MANHUA", "OEL"].contains(format)
    }
}
