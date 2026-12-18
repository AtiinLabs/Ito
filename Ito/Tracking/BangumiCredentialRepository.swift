import Foundation
import OSLog

nonisolated protocol BangumiCredentialProviding: Sendable {
    var scoreIdentity: TrackerScoreIdentity { get }
    func bootstrap() async -> (state: BangumiCredentialRepository.BootstrapState, isSignedIn: Bool)
    func currentCredential() async throws -> BangumiCredentialRepository.Session
    func currentPresentation() async -> BangumiCredentialRepository.Presentation?
    func persist(
        _ credential: BangumiCredentialRepository.Credential,
        isCurrent: @escaping @Sendable () -> Bool
    ) async throws -> UUID
    func logout() async throws -> UUID
}

actor BangumiCredentialRepository: BangumiCredentialProviding {
    nonisolated enum BootstrapState: Equatable, Sendable {
        case notStarted
        case ready
        case retryableProtectedDataFailure
        case permanentFailure
    }

    nonisolated enum CredentialError: Error, Equatable, Sendable, LocalizedError, TrackerUserFacingError {
        case notSignedIn
        case persistenceFailed
        case invalidStoredCredential

        var errorDescription: String? { userMessage }

        var userMessage: String {
            switch self {
            case .notSignedIn:
                String(localized: "Not signed in to Bangumi.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            case .persistenceFailed:
                String(localized: "Bangumi sign-in could not be saved securely. Try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            case .invalidStoredCredential:
                String(localized: "The saved Bangumi credential could not be read. Sign in again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            }
        }
    }

    nonisolated struct Credential: Codable, Equatable, Sendable {
        let accessToken: String
        let username: String
        let remoteUserID: Int

        fileprivate var isValid: Bool {
            !accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !accessToken.contains("\r") && !accessToken.contains("\n")
                && !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && remoteUserID > 0
        }
    }

    nonisolated struct Session: Sendable {
        let credential: Credential
        let identity: UUID
    }

    nonisolated struct Presentation: Sendable {
        let state: BootstrapState
        let credential: Credential?
        let identity: UUID
    }

    static let providerID = "bangumi"
    nonisolated let scoreIdentity = TrackerScoreIdentity()
    private let store: any TrackerCredentialStoring
    private var bootstrapState: BootstrapState = .notStarted
    private var credential: Credential?
    private var storageTail: Task<Void, Never>?
    private var mutationPending = 0

    init(store: any TrackerCredentialStoring) {
        self.store = store
    }

    var hasSession: Bool { credential != nil }

    /// Only consults the secure store; neither bootstrap nor protected-data recovery uses the network.
    func bootstrap() async -> (state: BootstrapState, isSignedIn: Bool) {
        await serialize { repository in
            await repository.loadStoredCredential()
            return (repository.bootstrapState, repository.credential != nil)
        }
    }

    private func loadStoredCredential() async {
        guard bootstrapState == .notStarted || bootstrapState == .retryableProtectedDataFailure else { return }
        do {
            if let stored = try await store.token(for: Self.providerID) {
                let decoded = try JSONDecoder().decode(Credential.self, from: Data(stored.utf8))
                guard decoded.isValid else { throw CredentialError.invalidStoredCredential }
                credential = decoded
            }
            bootstrapState = .ready
        } catch TrackerCredentialStoreError.protectedDataUnavailable {
            bootstrapState = .retryableProtectedDataFailure
        } catch {
            credential = nil
            bootstrapState = .permanentFailure
            AppLogger.auth.error("Reading Bangumi credentials failed.")
        }
    }

    /// Persist a verified PAT and its profile together. No in-memory replacement is published
    /// until the store has acknowledged it.
    @discardableResult
    func persist(
        _ replacement: Credential, isCurrent: @escaping @Sendable () -> Bool = { true }
    ) async throws -> UUID {
        guard replacement.isValid else { throw CredentialError.invalidStoredCredential }
        try Task.checkCancellation()
        let encoded = try Self.encoded(replacement)
        return try await mutate { repository in
            guard isCurrent() else { throw TrackerScoreEditingError.accountChanged }
            do {
                try await repository.store.setToken(encoded, for: Self.providerID)
            } catch {
                AppLogger.auth.error("Saving Bangumi credentials failed.")
                throw CredentialError.persistenceFailed
            }
            guard isCurrent() else {
                try await repository.restorePreviousCredential()
                throw TrackerScoreEditingError.accountChanged
            }
            repository.credential = replacement
            repository.bootstrapState = .ready
        }
    }

    /// Keep a superseded sign-in from becoming the durable account.
    private func restorePreviousCredential() async throws {
        do {
            if let credential {
                try await store.setToken(Self.encoded(credential), for: Self.providerID)
            } else {
                try await store.removeToken(for: Self.providerID)
            }
        } catch {
            credential = nil
            bootstrapState = .permanentFailure
            throw CredentialError.persistenceFailed
        }
    }

    /// The durable delete comes first; a failure keeps the current credential for a retry.
    @discardableResult
    func logout() async throws -> UUID {
        try await mutate { repository in
            try await repository.store.removeToken(for: Self.providerID)
            repository.credential = nil
            repository.bootstrapState = .ready
        }
    }

    func currentCredential() throws -> Session {
        guard mutationPending == 0 else { throw TrackerScoreEditingError.accountChanged }
        guard bootstrapState == .ready, let credential else {
            throw bootstrapState == .permanentFailure ? CredentialError.invalidStoredCredential : CredentialError.notSignedIn
        }
        return Session(credential: credential, identity: scoreIdentity.current)
    }

    func currentPresentation() -> Presentation? {
        guard mutationPending == 0 else { return nil }
        return Presentation(state: bootstrapState, credential: credential, identity: scoreIdentity.current)
    }

    private static func encoded(_ credential: Credential) throws -> String {
        // JSONEncoder guarantees UTF-8 output.
        String(bytes: try JSONEncoder().encode(credential), encoding: .utf8)!
    }

    private func mutate(
        _ operation: @escaping @Sendable (isolated BangumiCredentialRepository) async throws -> Void
    ) async throws -> UUID {
        mutationPending += 1
        scoreIdentity.rotate()
        let result: Result<UUID, any Error> = await serialize { repository in
            defer { repository.mutationPending -= 1 }
            do {
                try await operation(repository)
                repository.scoreIdentity.rotate()
                return .success(repository.scoreIdentity.current)
            } catch {
                return .failure(error)
            }
        }
        return try result.get()
    }

    private func serialize<Value: Sendable>(
        _ operation: @escaping @Sendable (isolated BangumiCredentialRepository) async -> Value
    ) async -> Value {
        let previous = storageTail
        let task = Task {
            await previous?.value
            return await operation(self)
        }
        storageTail = Task { _ = await task.value }
        return await task.value
    }
}
