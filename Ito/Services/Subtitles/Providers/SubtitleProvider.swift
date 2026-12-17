import Foundation

/// A subtitle source. Providers own their HTTP shape. They never log or publish request URLs, bodies,
/// titles, identifiers or keys.
nonisolated protocol SubtitleProvider: Sendable {
    var id: SubtitleProviderID { get }
    var capabilities: SubtitleProviderCapabilities { get }

    /// `credential` is nil for keyless providers; providers that need one declare `.requiresCredential`.
    func search(_ query: SubtitleProviderQuery, credential: SubtitleCredential?) async throws -> [SubtitleCandidate]
    func fetch(_ candidate: SubtitleCandidate, credential: SubtitleCredential?) async throws -> SubtitlePayload
}

/// Typed, body-free provider failures. `network` carries only the URLError code.
nonisolated enum SubtitleProviderError: Error, Equatable, Sendable {
    case unauthorized
    case rateLimited(until: Date)
    case quotaExceeded
    case notFound
    case payloadTooLarge
    case unsupportedFormat
    case noCues
    case decoding
    case invalidRequest
    case invalidResponse
    case httpStatus(Int)
    case network(URLError.Code)
    /// The request was refused by the app's network policy before or during transfer.
    case transportRefused
    /// The provider is missing app configuration (for example a build without an app key).
    case notConfigured
}
