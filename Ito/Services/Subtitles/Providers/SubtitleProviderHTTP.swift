import Foundation

/// The request path shared by subtitle providers. It enforces an exact https host allowlist, sends the key only to
/// the hosts authorized for it, sets the descriptive User-Agent, applies the rate gate, bounds the body and maps
/// status codes to typed, body-free errors.
nonisolated struct SubtitleProviderHTTP: Sendable {
    /// The bounded transport seam: `PolicyHTTPTransport.boundedData(for:limit:)` in production.
    typealias RequestData = @Sendable (URLRequest, _ limit: Int) async throws -> (Data, URLResponse)

    static let timeout: TimeInterval = 15
    static let searchResponseLimit = 1 * 1024 * 1024
    /// The archive ceiling. Processing enforces the 4 MiB raw-member limit after extraction.
    static let downloadResponseLimit = 16 * 1024 * 1024

    let allowedHosts: Set<String>
    /// The hosts that receive the key. Always a subset of `allowedHosts`.
    let authorizedHosts: Set<String>
    let gate: SubtitleRateGate
    let userAgent: String
    let requestData: RequestData

    init(
        allowedHosts: Set<String>,
        authorizedHosts: Set<String>,
        gate: SubtitleRateGate,
        userAgent: String = SubtitleProviderHTTP.userAgent(),
        requestData: @escaping RequestData
    ) {
        self.allowedHosts = allowedHosts
        self.authorizedHosts = authorizedHosts
        self.gate = gate
        self.userAgent = userAgent
        self.requestData = requestData
    }

    /// `Ito/<version> (iOS; +https://itoapp.moe)`. It carries only the app name and version.
    static func userAgent(appVersion: String = AppVersion.marketing) -> String {
        "Ito/\(appVersion) (iOS; +https://itoapp.moe)"
    }

    /// - Parameters:
    ///   - authorization: the provider's key. It is attached only when the URL's host is authorized.
    ///   - accept: the Accept header for API calls. Nil for downloads.
    ///   - limit: the largest body accepted, in bytes.
    func get(_ url: URL, authorization: String?, keyHeader: String = "Authorization", accept: String?, limit: Int) async throws -> Data {
        guard let host = Self.exactHost(of: url), allowedHosts.contains(host) else {
            throw SubtitleProviderError.invalidRequest
        }
        try await gate.admit()

        var request = URLRequest(url: url, timeoutInterval: Self.timeout)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let accept {
            request.setValue(accept, forHTTPHeaderField: "Accept")
        }
        if let authorization, authorizedHosts.contains(host) {
            request.setValue(authorization, forHTTPHeaderField: keyHeader)
        }

        let (data, _) = try await send(request, limit: limit)
        return data
    }

    /// Sends a request the caller built, such as a POST with a JSON body or extra auth headers. It applies the same
    /// host allowlist, rate gate, body bound and status mapping as `get`. The caller sets every header and the body.
    func perform(_ request: URLRequest, limit: Int) async throws -> Data {
        guard let url = request.url, let host = Self.exactHost(of: url), allowedHosts.contains(host) else {
            throw SubtitleProviderError.invalidRequest
        }
        try await gate.admit()
        let (data, _) = try await send(request, limit: limit)
        return data
    }

    private func send(_ request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await requestData(request, limit)
        } catch let error as CancellationError {
            throw error
        } catch let error as URLError {
            throw SubtitleProviderError.network(error.code)
        } catch let error as PolicyHTTPError where error == .payloadTooLarge {
            throw SubtitleProviderError.payloadTooLarge
        } catch {
            throw SubtitleProviderError.transportRefused
        }
        guard let http = response as? HTTPURLResponse else {
            throw SubtitleProviderError.invalidResponse
        }
        // Redirects are followed by the transport. The final host must still be allowlisted before anything is read.
        guard let finalURL = http.url, let finalHost = Self.exactHost(of: finalURL), allowedHosts.contains(finalHost) else {
            throw SubtitleProviderError.transportRefused
        }
        let headers = Self.headers(of: http)
        let blockedUntil = await gate.record(statusCode: http.statusCode, headers: headers)
        if !(200..<300).contains(http.statusCode), Self.errorCode(in: data) == "quota_exceeded" {
            throw SubtitleProviderError.quotaExceeded
        }
        if http.statusCode == 429, let blockedUntil {
            throw SubtitleProviderError.rateLimited(until: blockedUntil)
        }
        switch http.statusCode {
        case 200..<300: break
        case 401, 403: throw SubtitleProviderError.unauthorized
        case 404: throw SubtitleProviderError.notFound
        case 413: throw SubtitleProviderError.payloadTooLarge
        default: throw SubtitleProviderError.httpStatus(http.statusCode)
        }
        guard !data.isEmpty else { throw SubtitleProviderError.invalidResponse }
        guard data.count <= limit else { throw SubtitleProviderError.payloadTooLarge }
        if headers["content-type"]?.lowercased().contains("text/html") == true {
            throw SubtitleProviderError.invalidResponse
        }
        return (data, http)
    }

    /// The provider error code from a `{"error":{"code"}}` body. The message is never read.
    private static func errorCode(in data: Data) -> String? {
        (try? JSONDecoder().decode(ErrorEnvelope.self, from: data))?.error?.code
    }

    /// An https URL with no userinfo and no non-default port, whose lowercased host is returned.
    static func exactHost(of url: URL) -> String? {
        guard url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil,
              url.port == nil || url.port == 443,
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        return host
    }

    /// The response headers with lowercased names. A later duplicate replaces an earlier one.
    private static func headers(of response: HTTPURLResponse) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            guard let name = key as? String, let text = value as? String else { continue }
            result[name.lowercased()] = text
        }
        return result
    }
}

/// Decodes provider JSON. The decoder error is dropped so that no response content can reach a log or diagnostic.
nonisolated enum SubtitleProviderJSON {
    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw SubtitleProviderError.decoding
        }
    }
}

private nonisolated struct ErrorEnvelope: Decodable, Sendable {
    let error: ErrorBody?
}

private nonisolated struct ErrorBody: Decodable, Sendable {
    let code: String?
}
