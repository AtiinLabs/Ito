import Combine
import Foundation

/// Keychain seam for the OpenSubtitles account. `SubtitleCredentialStore` conforms.
protocol OpenSubtitlesCredentialStoring: Sendable {
    func accountSecret(_ account: SubtitleCredentialAccount) async throws -> String?
    func setAccountSecret(_ value: String, for account: SubtitleCredentialAccount) async throws
    func removeAccountSecret(_ account: SubtitleCredentialAccount) async throws
}

extension SubtitleCredentialStore: OpenSubtitlesCredentialStoring {}

/// Checks OpenSubtitles credentials before they are saved. `OpenSubtitlesSession` conforms.
protocol OpenSubtitlesSignInVerifying: Sendable {
    func login(username: String, password: String) async throws
}

extension OpenSubtitlesSession: OpenSubtitlesSignInVerifying {}

/// Drives the OpenSubtitles sign-in screen. Credentials are saved only after OpenSubtitles accepts them,
/// and are never published back, logged, or kept in the view model after a save.
@MainActor
final class OpenSubtitlesAccountViewModel: ObservableObject {
    enum Failure: Equatable {
        case invalidCredentials
        case signInUnavailable
        case keychainUnavailable
        case saveFailed
        case removeFailed
    }

    @Published private(set) var isSignedIn = false
    @Published private(set) var isBusy = false
    @Published private(set) var failure: Failure?
    @Published var usernameDraft = ""
    @Published var passwordDraft = ""

    private let credentials: any OpenSubtitlesCredentialStoring
    private let verifier: any OpenSubtitlesSignInVerifying

    init(credentials: any OpenSubtitlesCredentialStoring, verifier: any OpenSubtitlesSignInVerifying) {
        self.credentials = credentials
        self.verifier = verifier
    }

    var canSignIn: Bool {
        !usernameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !passwordDraft.isEmpty && !isBusy
    }

    func load() async {
        do {
            let username = try await credentials.accountSecret(.openSubtitlesUsername)
            let password = try await credentials.accountSecret(.openSubtitlesPassword)
            isSignedIn = username != nil && password != nil
            failure = nil
        } catch {
            failure = .keychainUnavailable
        }
    }

    func signIn() async {
        let username = usernameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let password = passwordDraft
        guard !username.isEmpty, !password.isEmpty, !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            try await verifier.login(username: username, password: password)
        } catch SubtitleProviderError.unauthorized {
            failure = .invalidCredentials
            return
        } catch {
            failure = .signInUnavailable
            return
        }
        do {
            try await storeCredentials(username: username, password: password)
            usernameDraft = ""
            passwordDraft = ""
            isSignedIn = true
            failure = nil
        } catch {
            failure = .saveFailed
        }
    }

    func signOut() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            try await credentials.removeAccountSecret(.openSubtitlesUsername)
            try await credentials.removeAccountSecret(.openSubtitlesPassword)
            isSignedIn = false
            failure = nil
        } catch {
            failure = .removeFailed
        }
    }

    /// Writes the username and password as a pair. A failed password write removes the username again,
    /// so a half-saved account is never reported as signed in.
    private func storeCredentials(username: String, password: String) async throws {
        try await credentials.setAccountSecret(username, for: .openSubtitlesUsername)
        do {
            try await credentials.setAccountSecret(password, for: .openSubtitlesPassword)
        } catch {
            try? await credentials.removeAccountSecret(.openSubtitlesUsername)
            throw error
        }
    }
}
