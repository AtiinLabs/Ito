import Combine
import Foundation
import MangaBakaSDK
import OSLog
import ito_runner

nonisolated enum MangaBakaTrackerError: Error, Equatable, Sendable, LocalizedError, TrackerUserFacingError {
    case invalidMediaID
    case invalidStatus(String)
    case unsupportedRemoteStatus(String)
    /// The linked series was merged into another MangaBaka series.
    case seriesMerged(into: Int)
    /// The linked series was removed from MangaBaka.
    case seriesUnavailable
    case missingLibraryState
    case invalidRemoteEntry

    var errorDescription: String? {
        switch self {
        case .invalidMediaID:
            String(localized: "The linked MangaBaka id is invalid.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .invalidStatus(let status):
            String(localized: "\(status) is not a library state MangaBaka supports.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .unsupportedRemoteStatus(let status):
            String(localized: "MangaBaka reports the library state \(status), which Ito does not support yet.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .seriesMerged(let id):
            String(localized: "MangaBaka merged this series into series \(String(id)). Stop tracking it and link it again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .seriesUnavailable:
            String(localized: "This series is no longer available on MangaBaka. Stop tracking it and link it again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .missingLibraryState:
            String(localized: "Choose a library status before adding this series to MangaBaka.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .invalidRemoteEntry:
            String(localized: "MangaBaka returned an incomplete or mismatched library entry. Try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        }
    }

    var userMessage: String {
        errorDescription ?? String(localized: "MangaBaka could not be reached.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
    }
}

/// The parts of a MangaBaka library entry and series that `MangaBakaWritePolicy` decides on.
nonisolated struct MangaBakaEntrySnapshot: Equatable, Sendable {
    nonisolated enum State: Equatable, Sendable {
        case reading
        case rereading
        case planToRead
        case considering
        case completed
        case paused
        case dropped
        case unknown(String)
    }

    /// `nil` when the series is not in the user's library.
    let state: State?
    /// Chapters read. MangaBaka allows fractional chapters, such as 12.5.
    let progress: Double
    /// The chapter count of a finished series; 0 when unknown or still releasing.
    let total: Int
    /// The series has not been published yet.
    let isUnreleased: Bool
    /// The user tracks this series by volumes only.
    let tracksVolumesOnly: Bool
}

/// The fields of one library write. `nil` fields are not sent.
nonisolated struct MangaBakaEntryPatch: Equatable, Sendable {
    var state: MangaBakaEntrySnapshot.State?
    var progress: Int?
}

/// Decides what Ito may write to a MangaBaka library entry, so that Ito never damages a library:
/// it never removes entries or lowers progress on its own, never touches dates, notes, priority,
/// privacy or reread counts, and on automatic sync only moves an entry the user is actively
/// reading. Ratings are written only by the separate, explicit score-editing capability.
nonisolated enum MangaBakaWritePolicy {
    /// - Parameters:
    ///   - snapshot: The entry and series as just read from MangaBaka.
    ///   - progress: The chapter to record.
    ///   - status: An explicit Ito tracker status from the tracker sheet, or `nil` for automatic sync.
    /// - Returns: The write to send, or `nil` to send nothing.
    static func patch(for snapshot: MangaBakaEntrySnapshot, progress: Int?, status: String?) throws -> MangaBakaEntryPatch? {
        guard let status else {
            return automaticPatch(for: snapshot, progress: progress)
        }
        return try explicitPatch(for: snapshot, progress: progress, status: status)
    }

    /// The Ito tracker status for an entry, or `nil` when the series is not in the library.
    static func trackerStatus(for snapshot: MangaBakaEntrySnapshot) throws -> String? {
        guard let state = snapshot.state else { return nil }
        switch state {
        case .reading: return "CURRENT"
        case .rereading: return "REPEATING"
        case .planToRead, .considering: return "PLANNING"
        case .completed: return "COMPLETED"
        case .paused: return "PAUSED"
        case .dropped: return "DROPPED"
        case .unknown(let raw): throw MangaBakaTrackerError.unsupportedRemoteStatus(raw)
        }
    }

    private static func automaticPatch(for snapshot: MangaBakaEntrySnapshot, progress: Int?) -> MangaBakaEntryPatch? {
        // Never create entries, touch unpublished series, or record nonsense progress automatically.
        guard let state = snapshot.state,
              !snapshot.isUnreleased,
              !snapshot.tracksVolumesOnly,
              let progress, progress > 0
        else {
            return nil
        }
        let target = capped(progress, total: snapshot.total)
        switch state {
        case .reading, .rereading:
            return Double(target) > snapshot.progress ? MangaBakaEntryPatch(progress: target) : nil
        case .planToRead where snapshot.progress == 0 && target == 1,
             .considering where snapshot.progress == 0 && target == 1:
            // Starting chapter 1 of a planned series; opening a later chapter is a peek.
            return MangaBakaEntryPatch(state: .reading, progress: 1)
        default:
            return nil
        }
    }

    private static func explicitPatch(for snapshot: MangaBakaEntrySnapshot, progress: Int?, status: String) throws -> MangaBakaEntryPatch? {
        if case .unknown(let raw) = snapshot.state {
            throw MangaBakaTrackerError.unsupportedRemoteStatus(raw)
        }
        var patch = MangaBakaEntryPatch()
        let rereading = status == "REPEATING"
        switch status {
        case "CURRENT": patch.state = .reading
        case "REPEATING": patch.state = .rereading
        case "PLANNING": patch.state = .planToRead
        case "COMPLETED": patch.state = .completed
        case "PAUSED": patch.state = .paused
        case "DROPPED": patch.state = .dropped
        default: throw MangaBakaTrackerError.invalidStatus(status)
        }
        // Ito shows `considering` as Planning; keeping Planning leaves it as it is.
        if patch.state == snapshot.state || patch.state == .planToRead && snapshot.state == .considering {
            patch.state = nil
        }
        if let progress, progress >= 0 {
            let target = capped(progress, total: snapshot.total)
            if snapshot.state == nil {
                patch.progress = target > 0 ? target : nil
            } else if rereading {
                // Starting a reread may reset progress. The sheet shows MangaBaka's progress rounded
                // down, so saving that value unchanged leaves a fractional chapter alone.
                patch.progress = progress != Int(snapshot.progress.rounded(.down)) ? target : nil
            } else {
                patch.progress = Double(target) > snapshot.progress ? target : nil
            }
        }
        return patch == MangaBakaEntryPatch() ? nil : patch
    }

    private static func capped(_ progress: Int, total: Int) -> Int {
        total > 0 ? min(progress, total) : progress
    }
}

/// MangaBaka tracking for manga and novels. See `MangaBakaWritePolicy` for what it writes.
@MainActor
public final class MangaBakaTracker: TrackerProvider, TrackerTokenAuthenticating, TrackerScoreEditing {
    /// Ito's MangaBaka OAuth client ID (a public application; public clients have no secret).
    static let clientID = "mIujtlrWyyjQyUEYToReIpJwsWeBJkaH"
    static let redirectURI = "ito://mangabaka-callback"

    public let identifier = MangaBakaCredentialRepository.providerID
    public let name = "MangaBaka"
    public let tracksAnime = false
    let tokenCreationURL = URL(string: "https://mangabaka.org/my/settings/api-and-apps")!

    @Published private(set) var isSignedIn = false
    @Published public private(set) var username: String?

    public var isAuthenticated: Bool {
        isSignedIn
    }

    private static let userAgent = "Ito/\(AppVersion.marketing) (https://github.com/AtiinLabs/Ito)"
    /// Tracker screens wait for a retry at most this long instead of the SDK's 30 seconds.
    private static let retryPolicy = MangaBakaRetryPolicy(maximumRetries: 2, initialDelay: 1, maximumDelay: 10)

    private let usernameKey = "mangabaka_username"
    private let credentialRepository: MangaBakaCredentialRepository
    private let oauth: MangaBakaOAuth
    private let usernameDefaults: UserDefaults
    private let session: URLSession
    private let authorities: AppNetworkAuthorityProvider?
    private let catalog: MangaBakaClient
    private var writeChains: [Int: Task<Void, any Error>] = [:]
    var scoreIdentity: TrackerScoreIdentity { credentialRepository.scoreIdentity }
    var scoreEditingIdentity: UUID { scoreIdentity.current }

    init(
        credentialRepository: MangaBakaCredentialRepository,
        oauth: MangaBakaOAuth,
        usernameDefaults: UserDefaults,
        session: URLSession = .shared,
        authorities: AppNetworkAuthorityProvider? = nil
    ) {
        self.credentialRepository = credentialRepository
        self.oauth = oauth
        self.usernameDefaults = usernameDefaults
        self.session = session
        self.authorities = authorities
        catalog = Self.client(credential: nil, session: session)
        username = usernameDefaults.string(forKey: usernameKey)
    }

    func bootstrapCredentials() async -> MangaBakaCredentialRepository.BootstrapState {
        let result = await credentialRepository.bootstrap()
        isSignedIn = result.isSignedIn
        if !result.isSignedIn, result.state == .ready {
            clearUsername()
        }
        return result.state
    }

    /// Signs in through MangaBaka's OAuth page with PKCE. The token is kept only once the API
    /// accepts it, so a sign-in that cannot sync fails here instead of later.
    public func authenticate(using oauthManager: OAuthManager) async throws {
        // Before the sign-in starts, so a refused sign-in never leaves an exchanged token to revoke.
        try authorities?.admit(.trackerWrite)
        let request = oauth.authorizationRequest()
        let callbackURL = try await oauthManager.authenticate(url: request.url, callbackScheme: "ito")
        let code = try oauth.authorizationCode(from: callbackURL, matching: request)
        try authorities?.admit(.trackerWrite)
        let token = try await oauth.exchangeCode(code, for: request)
        let profile: MangaBakaProfile
        do {
            try authorities?.admit(.trackerWrite)
            profile = try await Self.client(credential: .oauthAccessToken(token.accessToken), session: session).profile()
        } catch {
            AppLogger.auth.error("MangaBaka sign-in validation failed.")
            do {
                try authorities?.admit(.trackerWrite)
                try await oauth.revoke(token)
            } catch {}
            throw error
        }
        scoreIdentity.rotate()
        await credentialRepository.persist(.oauth(token))
        isSignedIn = true
        storeUsername(of: profile)
    }

    /// Signs in with a Personal Access Token the user created on mangabaka.org.
    func authenticate(token: String) async throws {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw TrackerTokenError.rejected }
        let profile: MangaBakaProfile
        do {
            try authorities?.admit(.trackerWrite)
            profile = try await Self.client(credential: .personalAccessToken(token), session: session).profile()
        } catch MangaBakaError.unauthorized, MangaBakaError.forbidden {
            throw TrackerTokenError.rejected
        }
        scoreIdentity.rotate()
        await credentialRepository.persist(.personalAccessToken(token))
        isSignedIn = true
        storeUsername(of: profile)
    }

    public func logout() async throws {
        scoreIdentity.rotate()
        let token = try await credentialRepository.logout()
        isSignedIn = false
        clearUsername()
        if let token {
            // Ending the session on MangaBaka is best effort; the local session is already gone.
            do {
                try authorities?.admit(.trackerWrite)
                try await oauth.revoke(token)
            } catch {}
        }
    }

    public func searchMedia(title: String, isAnime: Bool) async throws -> [TrackerMedia] {
        let query = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isAnime, !query.isEmpty else { return [] }
        // Every content rating: the user is looking for a series they are already reading.
        try authorities?.admit(.trackerWrite)
        let page = try await catalog.searchSeries(SeriesSearchQuery(
            text: query,
            contentRatings: [.safe, .suggestive, .erotica, .pornographic],
            limit: 10
        ))
        return page.items.filter { $0.state == .active }.map(Self.trackerMedia)
    }

    public func getMediaListEntry(mediaId: String) async throws -> TrackerMediaEntry? {
        let entry = try await read(try Self.seriesID(mediaId))
        guard let status = try MangaBakaWritePolicy.trackerStatus(for: entry.snapshot), let library = entry.library else {
            return nil
        }
        return TrackerMediaEntry(
            status: status,
            progress: Int(entry.snapshot.progress),
            // MangaBaka rates 0–100; Ito shows scores out of 10.
            score: library.rating.flatMap { $0 > 0 ? $0 / 10 : nil },
            startDate: Self.date(from: library.startDate),
            finishDate: Self.date(from: library.finishDate)
        )
    }

    public func updateProgress(mediaId: String, progress: Int?, status: String?) async throws {
        let id = try Self.seriesID(mediaId)
        try await enqueueWrite(id: id) {
            try await self.applyProgress(id: id, progress: progress, status: status)
        }
    }

    private func enqueueWrite(
        id: Int, cancellable: Bool = false, operation: @escaping @MainActor () async throws -> Void
    ) async throws {
        // Manual ratings and ordinary progress share this chain.
        // One write per entry at a time, so each pre-read sees the previous write.
        let previous = writeChains[id]
        let task = Task { @MainActor in
            // Cancellation must not let a later write bypass an outstanding predecessor.
            _ = await previous?.result
            if cancellable { try Task.checkCancellation() }
            try await operation()
        }
        writeChains[id] = task
        defer {
            if writeChains[id] == task {
                writeChains[id] = nil
            }
        }
        if cancellable {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } else {
            try await task.value
        }
    }

    private func applyProgress(id: Int, progress: Int?, status: String?) async throws {
        // Fail closed: without a fresh read of the entry and series, nothing is written.
        let entry = try await read(id)
        guard let patch = try MangaBakaWritePolicy.patch(for: entry.snapshot, progress: progress, status: status) else {
            return
        }
        let changes = LibraryEntryChanges(
            state: patch.state.map(Self.libraryState),
            progressChapter: patch.progress.map(Double.init)
        )
        if entry.library == nil {
            guard changes.state != nil else {
                return
            }
            try await perform { try await $0.createLibraryEntry(seriesID: id, changes) }
        } else {
            try await perform { try await $0.updateLibraryEntry(seriesID: id, changes) }
        }
    }

    func getScoreFormat() async throws -> TrackerScoreFormat {
        return .numeric100
    }

    private func validate(_ context: TrackerScoreSession?) async throws {
        guard let context else { return }
        try Task.checkCancellation()
        guard context.identity == scoreEditingIdentity else { throw TrackerScoreEditingError.accountChanged }
        guard context.format == .numeric100 else { throw TrackerScoreEditingError.scoreFormatChanged }
    }

    func getMediaListEntry(mediaId: String, scoreSession: TrackerScoreSession) async throws -> TrackerMediaEntry? {
        try await validate(scoreSession)
        let entry = try await read(Self.seriesID(mediaId), scoreSession: scoreSession)
        try await validate(scoreSession)
        guard let library = entry.library,
              let status = try MangaBakaWritePolicy.trackerStatus(for: entry.snapshot) else { return nil }
        return TrackerMediaEntry(
            status: status,
            progress: Int(entry.snapshot.progress),
            score: library.rating.flatMap { $0 > 0 ? $0 : nil },
            startDate: Self.date(from: library.startDate),
            finishDate: Self.date(from: library.finishDate)
        )
    }

    func updateEntry(
        mediaId: String, progress: Int?, status: String?, score: Double?, scoreSession: TrackerScoreSession?
    ) async throws {
        // A score must never escape the account-bound manual editing path.
        if let score {
            guard scoreSession != nil else { throw TrackerScoreEditingError.accountChanged }
            // MangaBaka's native schema permits numbers, not just integer UI steps.
            guard score.isFinite, (0...100).contains(score) else { throw TrackerScoreEditingError.invalidScore }
        }
        let id = try Self.seriesID(mediaId)
        try await enqueueWrite(id: id, cancellable: scoreSession != nil) {
            try await self.validate(scoreSession)
            let entry = try await self.read(id, scoreSession: scoreSession)
            try await self.validate(scoreSession)
            // Even rating-only edits must fail closed for an unknown or missing remote state.
            _ = try MangaBakaWritePolicy.trackerStatus(for: entry.snapshot)
            var patch: MangaBakaEntryPatch?
            if let status {
                patch = try MangaBakaWritePolicy.patch(for: entry.snapshot, progress: progress, status: status)
            } else if let progress, progress >= 0 {
                // An omitted status is not authorization to restart a reread.
                let target = entry.snapshot.total > 0 ? min(progress, entry.snapshot.total) : progress
                if Double(target) > entry.snapshot.progress {
                    patch = MangaBakaEntryPatch(progress: target)
                }
            }
            guard entry.library != nil || patch?.state != nil else {
                throw MangaBakaTrackerError.missingLibraryState
            }
            let rating = score.flatMap { $0 == (entry.library?.rating ?? 0) ? nil : $0 }
            guard patch != nil || rating != nil else { return }
            let changes = LibraryEntryChanges(
                state: patch?.state.map(Self.libraryState),
                progressChapter: patch?.progress.map(Double.init),
                rating: rating
            )
            // SDK contract: any acknowledged 2xx succeeds, including an empty 204 response;
            // transport failure/cancellation has an unknown outcome and is not replayed.
            try await self.perform(scoreSession: scoreSession) { client in
                if entry.library == nil {
                    try await client.createLibraryEntry(seriesID: id, changes)
                } else {
                    try await client.updateLibraryEntry(seriesID: id, changes)
                }
            }
            try await self.validate(scoreSession)
        }
    }

    private struct RemoteEntry {
        let snapshot: MangaBakaEntrySnapshot
        let library: LibraryEntry?
    }

    private func read(_ id: Int, scoreSession: TrackerScoreSession? = nil) async throws -> RemoteEntry {
        try await validate(scoreSession)
        try authorities?.admit(.trackerWrite)
        async let seriesRead = catalog.series(id: id)
        let library = try await perform(scoreSession: scoreSession) { try await $0.libraryEntry(seriesID: id) }
        try await validate(scoreSession)
        let series = try await seriesRead
        try await validate(scoreSession)
        guard series.id == id, library == nil || library?.seriesID == id else {
            throw MangaBakaTrackerError.invalidRemoteEntry
        }
        switch series.state {
        case .active:
            break
        case .merged:
            guard let target = series.mergedWith else { throw MangaBakaTrackerError.seriesUnavailable }
            throw MangaBakaTrackerError.seriesMerged(into: target)
        default:
            throw MangaBakaTrackerError.seriesUnavailable
        }
        let chapters = library?.progressChapter ?? 0
        if scoreSession != nil {
            // Validate native baselines before conversion or comparison, without discarding
            // fractional progress or treating the provider's null values as malformed.
            guard chapters.isFinite, (0...10_000).contains(chapters),
                  library?.rating.map({ $0.isFinite && (0...100).contains($0) }) ?? true else {
                throw MangaBakaTrackerError.invalidRemoteEntry
            }
        }
        return RemoteEntry(
            snapshot: MangaBakaEntrySnapshot(
                state: library.map { Self.snapshotState($0.state) },
                progress: chapters,
                total: series.status == .completed ? Self.count(series.totalChapters) ?? 0 : 0,
                isUnreleased: series.status == .upcoming,
                tracksVolumesOnly: chapters == 0 && (library?.progressVolume ?? 0) > 0
            ),
            library: library
        )
    }

    /// Runs a library request with the saved credential. After a 401 it retries once with a
    /// refreshed OAuth token, or with a credential saved since the request started; it signs out
    /// when MangaBaka rejects the session, including a token rejected again right after a refresh.
    /// A failure from a session that has since been replaced leaves the new session signed in.
    private func perform<T>(
        scoreSession: TrackerScoreSession? = nil,
        _ operation: (MangaBakaClient) async throws -> T
    ) async throws -> T {
        try await validate(scoreSession)
        do {
            let credential = try await credentialRepository.validCredential()
            try await validate(scoreSession)
            do {
                // Checked before every request, so a refusal always means nothing was sent.
                try authorities?.admit(.trackerWrite)
                let result = try await operation(Self.client(credential: credential, session: session))
                try await validate(scoreSession)
                return result
            } catch MangaBakaError.unauthorized {
                try await validate(scoreSession)
                let replacement = try await credentialRepository.credential(replacing: credential)
                try await validate(scoreSession)
                do {
                    try authorities?.admit(.trackerWrite)
                    let result = try await operation(Self.client(credential: replacement, session: session))
                    try await validate(scoreSession)
                    return result
                } catch MangaBakaError.unauthorized {
                    try await validate(scoreSession)
                    throw await credentialRepository.rejected(replacement)
                }
            }
        } catch let error as MangaBakaCredentialRepository.CredentialError {
            if await !credentialRepository.hasSession {
                markSignedOut()
            }
            try await validate(scoreSession)
            throw error
        } catch {
            try await validate(scoreSession)
            throw error
        }
    }

    private func storeUsername(of profile: MangaBakaProfile) {
        if let name = profile.preferredUsername ?? profile.nickname {
            username = name
            usernameDefaults.set(name, forKey: usernameKey)
        } else {
            clearUsername()
        }
    }

    private func markSignedOut() {
        isSignedIn = false
        clearUsername()
    }

    private func clearUsername() {
        username = nil
        usernameDefaults.removeObject(forKey: usernameKey)
    }

    private static func client(credential: MangaBakaCredential?, session: URLSession) -> MangaBakaClient {
        MangaBakaClient(
            configuration: MangaBakaConfiguration(
                userAgent: userAgent,
                credentialProvider: credential,
                retryPolicy: retryPolicy
            ),
            session: session
        )
    }

    private static func seriesID(_ mediaID: String) throws -> Int {
        guard let id = Int(mediaID), id > 0 else { throw MangaBakaTrackerError.invalidMediaID }
        return id
    }

    private static func snapshotState(_ state: LibraryState?) -> MangaBakaEntrySnapshot.State {
        switch state {
        case .reading?: .reading
        case .rereading?: .rereading
        case .planToRead?: .planToRead
        case .considering?: .considering
        case .completed?: .completed
        case .paused?: .paused
        case .dropped?: .dropped
        case let other?: .unknown(other.rawValue)
        case nil: .unknown("none")
        }
    }

    private static func libraryState(_ state: MangaBakaEntrySnapshot.State) -> LibraryState {
        switch state {
        case .reading: .reading
        case .rereading: .rereading
        case .planToRead: .planToRead
        case .considering: .considering
        case .completed: .completed
        case .paused: .paused
        case .dropped: .dropped
        case .unknown(let raw): LibraryState(rawValue: raw)
        }
    }

    private static func trackerMedia(_ series: Series) -> TrackerMedia {
        let title = series.title(preferring: ["en", "ja-Latn", "ja"]) ?? "MangaBaka \(series.id)"
        let romanized = series.titles.first { $0.language == "ja-Latn" && $0.isPrimary }?.title
        return TrackerMedia(
            id: String(series.id),
            title: title,
            titleRomaji: romanized == title ? nil : romanized,
            coverImage: (series.cover.x250 ?? series.cover.raw)?.absoluteString,
            format: format(series.type),
            episodes: nil,
            chapters: count(series.totalChapters)
        )
    }

    /// Ito's format names. Every MangaBaka type is read, so each maps to a reading format.
    private static func format(_ type: SeriesType) -> String {
        switch type {
        case .novel: "NOVEL"
        case .manhwa: "MANHWA"
        case .manhua: "MANHUA"
        case .oel: "OEL"
        default: "MANGA"
        }
    }

    private static func count(_ value: Double?) -> Int? {
        guard let value, value.isFinite, value >= 1, value < 1_000_000 else { return nil }
        return Int(value)
    }

    private static func date(from day: LibraryDate?) -> Date? {
        guard let day else { return nil }
        return Calendar.current.date(from: DateComponents(year: day.year, month: day.month, day: day.day))
    }
}
