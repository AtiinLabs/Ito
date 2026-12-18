import Foundation
import ito_runner

nonisolated enum PluginImageTransportError: LocalizedError, Equatable, Sendable {
    case invalidURL
    case userInfoNotAllowed
    case unpermittedOrigin
    case unpermittedScheme
    case invalidHeaderName
    case invalidHeaderValue
    case prohibitedHeader
    case crossOriginRedirectBlocked
    case httpsDowngradeBlocked
    case badServerResponse
    case nonHTTPResponse
    case downloadFailed

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return String(localized: "The image URL is invalid.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .userInfoNotAllowed:
            return String(localized: "Credentials or user information are not allowed in image URLs.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .unpermittedOrigin:
            return String(localized: "The image URL origin is not permitted.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .unpermittedScheme:
            return String(localized: "The image URL scheme must be HTTP or HTTPS.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .invalidHeaderName:
            return String(localized: "An HTTP header name contains invalid characters.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .invalidHeaderValue:
            return String(localized: "An HTTP header value contains invalid newline characters.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .prohibitedHeader:
            return String(localized: "The specified HTTP header is prohibited.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .crossOriginRedirectBlocked:
            return String(localized: "Cross-origin redirects are blocked for plugin image requests.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .httpsDowngradeBlocked:
            return String(localized: "HTTPS to HTTP redirect downgrades are prohibited.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .badServerResponse:
            return String(localized: "The server returned a non-success response.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .nonHTTPResponse:
            return String(localized: "The server did not return a valid HTTP response.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .downloadFailed:
            return String(localized: "The image could not be downloaded. Check the connection and source settings.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        }
    }
}

/// Each source's requests use its own connection pool, replaced when its trust changes; see
/// `PluginSessionPool`.
nonisolated final class PluginImageTransport: Sendable {
    private let sessions: PluginSessionPool
    private let trust: PluginTrustStore?
    private let userAgent: WebKitUserAgent
    private let schedulers: HostRequestSchedulerRegistry

    private static let prohibitedHeaders: Set<String> = [
        "host",
        "connection",
        "keep-alive",
        "proxy-authenticate",
        "proxy-authorization",
        "te",
        "trailer",
        "transfer-encoding",
        "upgrade",
        "content-length"
    ]

    // RFC 9110 token characters: DIGIT, ALPHA, and "!#$%&'*+-.^_`|~"
    private static let validHeaderNameChars = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789!#$%&'*+-.^_`|~"
    )

    init(
        configuration: URLSessionConfiguration = .ephemeral,
        trust: PluginTrustStore? = nil,
        userAgent: WebKitUserAgent,
        schedulers: HostRequestSchedulerRegistry = .shared
    ) {
        let config: URLSessionConfiguration
        if let copied = configuration.copy() as? URLSessionConfiguration {
            config = copied
        } else {
            config = .ephemeral
        }
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        self.sessions = PluginSessionPool(configuration: config, trust: trust)
        self.trust = trust
        self.userAgent = userAgent
        self.schedulers = schedulers
    }

    struct NormalizedOrigin: Equatable, Hashable, CustomStringConvertible, Sendable {
        let scheme: String
        let host: String
        let port: Int

        var description: String {
            let isDefaultPort = (scheme == "http" && port == 80) || (scheme == "https" && port == 443)
            if isDefaultPort {
                return "\(scheme)://\(host)"
            } else {
                return "\(scheme)://\(host):\(port)"
            }
        }
    }

    static func parseAndNormalizeOrigin(from url: URL) throws -> NormalizedOrigin {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw PluginImageTransportError.invalidURL
        }
        return try parseAndNormalizeOrigin(from: components)
    }

    static func parseAndNormalizeOrigin(from string: String) throws -> NormalizedOrigin {
        guard let components = URLComponents(string: string) else {
            throw PluginImageTransportError.invalidURL
        }
        return try parseAndNormalizeOrigin(from: components)
    }

    private static func parseAndNormalizeOrigin(from components: URLComponents) throws -> NormalizedOrigin {
        if components.user != nil || components.password != nil {
            throw PluginImageTransportError.userInfoNotAllowed
        }

        guard let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw PluginImageTransportError.unpermittedScheme
        }

        guard let host = components.host?.lowercased(), !host.isEmpty else {
            throw PluginImageTransportError.invalidURL
        }

        let port: Int
        if let explicitPort = components.port {
            guard explicitPort > 0 && explicitPort <= 65535 else {
                throw PluginImageTransportError.invalidURL
            }
            port = explicitPort
        } else {
            port = (scheme == "https") ? 443 : 80
        }

        return NormalizedOrigin(scheme: scheme, host: host, port: port)
    }

    private static func validateHeaders(_ headers: [String: String]?) throws -> [String: String] {
        guard let headers = headers, !headers.isEmpty else {
            return [:]
        }

        var validated: [String: String] = [:]
        for (name, value) in headers {
            guard !name.isEmpty else {
                throw PluginImageTransportError.invalidHeaderName
            }

            guard name.unicodeScalars.allSatisfy({ validHeaderNameChars.contains($0) }) else {
                throw PluginImageTransportError.invalidHeaderName
            }

            if value.utf8.contains(where: { $0 == 0x0D || $0 == 0x0A }) {
                throw PluginImageTransportError.invalidHeaderValue
            }

            let lowerName = name.lowercased()
            if prohibitedHeaders.contains(lowerName) {
                throw PluginImageTransportError.prohibitedHeader
            }

            validated[name] = value
        }

        return validated
    }

    func fetch(
        url: URL,
        headers: [String: String]?,
        allowedOrigins: [String],
        pluginID: String? = nil,
        authority: NetworkRequestAuthority? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        try authority?.check()
        let initialOrigin = try Self.parseAndNormalizeOrigin(from: url)

        var normalizedAllowedOrigins = Set<NormalizedOrigin>()
        for allowed in allowedOrigins {
            let norm = try Self.parseAndNormalizeOrigin(from: allowed)
            normalizedAllowedOrigins.insert(norm)
        }

        guard normalizedAllowedOrigins.contains(initialOrigin) else {
            throw PluginImageTransportError.unpermittedOrigin
        }

        let validatedHeaders = try Self.validateHeaders(headers)
        // Direct image transfers share the plugin's host history with its runners and downloads. No
        // image-specific rate is imposed: the scheduler's hard ceiling applies, with the contract's maximum
        // queue-wait budget across the transfer and all its hops. Requests without a plugin stay unchanged.
        let pacer = pluginID.map {
            HostCallPacer(scheduler: schedulers.scheduler(for: $0), pacing: nil, maxQueueWaitMs: 60_000)
        }
        if let pacer, let ticket = pacer.enqueue(for: url) {
            do { try await pacer.wait(for: ticket) } catch is HostQueueDeadline {
                throw PluginImageTransportError.downloadFailed
            }
            try Task.checkCancellation()
            try authority?.check()
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        for (key, val) in validatedHeaders {
            request.setValue(val, forHTTPHeaderField: key)
        }
        let wireRequest = try await userAgent.withUserAgent(request)

        let delegate = RedirectDelegate(
            originalOrigin: initialOrigin,
            explicitHeaders: validatedHeaders,
            pluginID: pluginID,
            trust: trust,
            authority: authority,
            pacer: pacer,
            userAgent: userAgent
        )

        do {
            let sessions = self.sessions
            let transfer: @Sendable () async throws -> (Data, URLResponse) = {
                try await withTaskCancellationHandler {
                    try await sessions.withSession(for: pluginID) { session in
                        try await session.data(for: wireRequest, delegate: delegate)
                    }
                } onCancel: {
                    pacer?.cancelHop()
                }
            }
            let data: Data
            let response: URLResponse
            if let authority {
                (data, response) = try await authority.perform(transfer)
            } else {
                (data, response) = try await transfer()
            }

            if let redirectError = delegate.redirectError {
                throw redirectError
            }

            guard let httpResponse = response as? HTTPURLResponse else {
                throw PluginImageTransportError.nonHTTPResponse
            }

            guard (200...299).contains(httpResponse.statusCode) else {
                throw PluginImageTransportError.badServerResponse
            }

            return (data, httpResponse)
        } catch {
            if !Task.isCancelled, let refusal = delegate.policyRefusal { throw refusal }
            if !Task.isCancelled, let trustError = delegate.trustError { throw trustError }
            if let redirectError = delegate.redirectError {
                throw redirectError
            }
            if let safeError = error as? PluginImageTransportError {
                throw safeError
            }
            // A typed host outcome is the answer, never a generic download failure.
            if error is HostNetworkPolicyOutcome { throw error }
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            if (error as? URLError)?.code == .timedOut { throw ItoError.hostCallTimedOut(.net) }
            // Foundation errors can retain signed URLs in userInfo, including when their
            // localized description looks harmless. Do not let that request material escape.
            throw PluginImageTransportError.downloadFailed
        }
    }
}

private final class RedirectDelegate: PluginTrustDelegate, @unchecked Sendable {
    private let originalOrigin: PluginImageTransport.NormalizedOrigin
    private let explicitHeaders: [String: String]
    private let lock = NSLock()
    private var _redirectError: Error?
    private var _policyRefusal: Error?
    private let authority: NetworkRequestAuthority?
    private let pacer: HostCallPacer?
    private let userAgent: WebKitUserAgent

    init(
        originalOrigin: PluginImageTransport.NormalizedOrigin,
        explicitHeaders: [String: String],
        pluginID: String?,
        trust: PluginTrustStore?,
        authority: NetworkRequestAuthority? = nil,
        pacer: HostCallPacer?,
        userAgent: WebKitUserAgent
    ) {
        self.originalOrigin = originalOrigin
        self.explicitHeaders = explicitHeaders
        self.authority = authority
        self.pacer = pacer
        self.userAgent = userAgent
        super.init(pluginID: pluginID, trustStore: trust)
    }

    var redirectError: Error? {
        lock.lock()
        defer { lock.unlock() }
        return _redirectError
    }

    var policyRefusal: Error? {
        lock.lock()
        defer { lock.unlock() }
        return _policyRefusal
    }

    private func setRedirectError(_ error: Error) {
        lock.lock()
        _redirectError = error
        lock.unlock()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        do {
            try authority?.check()
        } catch {
            lock.lock()
            _policyRefusal = error
            lock.unlock()
            completionHandler(nil)
            task.cancel()
            return
        }
        guard let newURL = request.url else {
            setRedirectError(PluginImageTransportError.invalidURL)
            completionHandler(nil)
            task.cancel()
            return
        }

        let newOrigin: PluginImageTransport.NormalizedOrigin
        do {
            newOrigin = try PluginImageTransport.parseAndNormalizeOrigin(from: newURL)
        } catch {
            setRedirectError(error)
            completionHandler(nil)
            task.cancel()
            return
        }

        if originalOrigin.scheme == "https" && newOrigin.scheme == "http" {
            setRedirectError(PluginImageTransportError.httpsDowngradeBlocked)
            completionHandler(nil)
            task.cancel()
            return
        }

        guard newOrigin == originalOrigin else {
            setRedirectError(PluginImageTransportError.crossOriginRedirectBlocked)
            completionHandler(nil)
            task.cancel()
            return
        }

        guard let pacer, let ticket = pacer.enqueueHop(for: newURL) else {
            completionHandler(restoringExplicitHeaders(to: request))
            return
        }
        Task { [self] in
            do {
                try await pacer.wait(for: ticket)
                try authority?.check()
                let redirected = try await userAgent.withUserAgent(restoringExplicitHeaders(to: request))
                try authority?.check()
                completionHandler(redirected)
            } catch is HostQueueDeadline {
                setRedirectError(PluginImageTransportError.downloadFailed)
                completionHandler(nil)
                task.cancel()
            } catch {
                recordPolicyRefusal(error)
                completionHandler(nil)
                task.cancel()
            }
        }
    }

    private func recordPolicyRefusal(_ error: any Error) {
        lock.withLock { _policyRefusal = error }
    }

    private func restoringExplicitHeaders(to request: URLRequest) -> URLRequest {
        var redirectedRequest = request
        for (name, val) in explicitHeaders {
            if redirectedRequest.value(forHTTPHeaderField: name) == nil {
                redirectedRequest.setValue(val, forHTTPHeaderField: name)
            }
        }
        return redirectedRequest
    }
}
