import Foundation

/// Owns the OpenSubtitles API key, the sign-in token and the shared HTTP client.
/// The token lives only in memory, lasts 24 hours, and is reused until it expires.
actor OpenSubtitlesSession {
    static let host = "api.opensubtitles.com"
    static let tokenLifetime: TimeInterval = 24 * 60 * 60
    static let loginInterval: TimeInterval = 1

    nonisolated let appKey: String?
    nonisolated let http: SubtitleProviderHTTP

    private let credentials: SubtitleCredentialStore
    private let now: @Sendable () -> Date
    private var token: String?
    private var tokenExpiry: Date?
    /// The account the cached token belongs to; a different or removed stored account invalidates it.
    private var tokenUsername: String?
    private var lastLoginAttempt: Date?
    /// The sign-in in flight for the stored account. Concurrent callers await it instead of signing in again.
    private var pendingLogin: Task<String?, Never>?

    init(
        appKey: String? = OpenSubtitlesAppKey.current,
        credentials: SubtitleCredentialStore,
        gate: SubtitleRateGate = SubtitleRateGate(),
        now: @escaping @Sendable () -> Date = { Date() },
        requestData: @escaping SubtitleProviderHTTP.RequestData
    ) {
        self.appKey = appKey
        self.credentials = credentials
        self.now = now
        http = SubtitleProviderHTTP(
            allowedHosts: [Self.host],
            authorizedHosts: [Self.host],
            gate: gate,
            userAgent: "Ito v\(AppVersion.marketing)",
            requestData: requestData
        )
    }

    /// Signs in with the given account for settings. Bad credentials throw `.unauthorized`.
    func login(username: String, password: String) async throws {
        try await signIn(username: username, password: password)
    }

    /// Returns a valid token for the stored account, or nil when the request should go anonymous:
    /// no account is stored, sign-in failed or is paced, or the account cannot be read. The stored account is read
    /// on every call, so signing out or switching accounts in settings takes effect on the next request.
    func bearerToken() async -> String? {
        guard let account = await storedAccount() else {
            logout()
            return nil
        }
        if tokenUsername != account.username {
            logout()
        }
        if let cached = cachedToken() {
            return cached
        }
        if let pendingLogin {
            return await pendingLogin.value
        }
        let login = Task { await self.completeStoredLogin(account) }
        pendingLogin = login
        return await login.value
    }

    /// Drops a token the server rejected so the next caller signs in again or goes anonymous.
    func discardToken(_ rejected: String) {
        guard token == rejected else { return }
        token = nil
        tokenExpiry = nil
    }

    func logout() {
        token = nil
        tokenExpiry = nil
        tokenUsername = nil
    }

    /// Builds a request for the given API path. Throws `.notConfigured` when no app key is available.
    nonisolated func apiRequest(
        _ path: String,
        query: [URLQueryItem] = [],
        method: String = "GET",
        body: Data? = nil,
        bearer: String?
    ) throws -> URLRequest {
        guard let appKey, !appKey.isEmpty else {
            throw SubtitleProviderError.notConfigured
        }
        guard let url = Self.url(path: path, query: query) else {
            throw SubtitleProviderError.invalidRequest
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(appKey, forHTTPHeaderField: "Api-Key")
        request.setValue(http.userAgent, forHTTPHeaderField: "User-Agent")
        if let bearer {
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    /// OpenSubtitles' canonical query form: names sorted by the caller, values lowercase, spaces as `+`. Any other
    /// spelling is answered with a redirect that misses its cache.
    nonisolated static func url(path: String, query: [URLQueryItem] = []) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = "/api/v1/\(path)"
        if !query.isEmpty {
            components.percentEncodedQuery = query
                .map { "\(queryEncoded($0.name))=\(queryEncoded($0.value ?? ""))" }
                .joined(separator: "&")
        }
        return components.url
    }

    private nonisolated static let queryAllowed = CharacterSet(charactersIn:
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~, ")

    private nonisolated static func queryEncoded(_ value: String) -> String {
        (value.addingPercentEncoding(withAllowedCharacters: queryAllowed) ?? "").replacingOccurrences(of: " ", with: "+")
    }

    private func cachedToken() -> String? {
        guard let token, let tokenExpiry, tokenExpiry > now() else { return nil }
        return token
    }

    private func storedAccount() async -> (username: String, password: String)? {
        guard let username = try? await credentials.accountSecret(.openSubtitlesUsername),
              let password = try? await credentials.accountSecret(.openSubtitlesPassword) else {
            return nil
        }
        return (username, password)
    }

    /// Runs the stored-account sign-in and clears the shared task once it finishes. Failures become nil.
    private func completeStoredLogin(_ account: (username: String, password: String)) async -> String? {
        defer { pendingLogin = nil }
        do {
            try await signIn(username: account.username, password: account.password)
            return token
        } catch {
            return nil
        }
    }

    /// Signs in and caches the token on success. Failed attempts are never cached, and a second attempt within
    /// the pacing interval is refused.
    private func signIn(username: String, password: String) async throws {
        let attemptTime = now()
        if let last = lastLoginAttempt {
            let allowedAt = last.addingTimeInterval(Self.loginInterval)
            if allowedAt > attemptTime {
                throw SubtitleProviderError.rateLimited(until: allowedAt)
            }
        }
        lastLoginAttempt = attemptTime

        let body = try JSONEncoder().encode(LoginBody(username: username, password: password))
        let request = try apiRequest("login", method: "POST", body: body, bearer: nil)
        let data = try await http.perform(request, limit: SubtitleProviderHTTP.searchResponseLimit)
        let response = try SubtitleProviderJSON.decode(LoginResponse.self, from: data)
        guard let issued = response.token, !issued.isEmpty else {
            throw SubtitleProviderError.invalidResponse
        }
        token = issued
        tokenExpiry = attemptTime.addingTimeInterval(Self.tokenLifetime)
        tokenUsername = username
    }
}

private nonisolated struct LoginBody: Encodable {
    let username: String
    let password: String
}

private nonisolated struct LoginResponse: Decodable {
    let token: String?
}
