import Foundation
import ito_runner

nonisolated struct AniSkipEpisode: Equatable, Sendable {
    let malID: Int
    let number: Double
}

nonisolated struct AniSkipSegment: Equatable, Sendable {
    let kind: Kind
    let start: Double
    let end: Double

    nonisolated enum Kind: String, Sendable {
        case intro = "op"
        case outro = "ed"
    }
}

nonisolated protocol AniSkipLoading: Sendable {
    func segments(for episode: AniSkipEpisode, duration: Double) async throws -> [AniSkipSegment]
}

nonisolated struct AniSkipClient: AniSkipLoading {
    private static let endpoint = URL(string: "https://api.aniskip.com/v2/skip-times")!
    /// Streams often run longer or shorter than the release AniSkip timed (added end cards, trimmed previews), so a
    /// submission is still used within this many seconds of the stream's length.
    private static let durationTolerance = 60.0

    private let requestData: @Sendable (URLRequest) async throws -> (Data, URLResponse)

    init(
        authority: @escaping @Sendable () -> NetworkRequestAuthority,
        session: URLSession = URLSession(configuration: .ephemeral)
    ) {
        requestData = { request in
            try await PolicyHTTPTransport(session: session, authority: authority()).data(for: request)
        }
    }

    /// A typed request seam for deterministic tests; production callers use the policy transport initializer.
    init(requestData: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) {
        self.requestData = requestData
    }

    func segments(for episode: AniSkipEpisode, duration: Double) async throws -> [AniSkipSegment] {
        guard episode.malID > 0,
              episode.number.isFinite,
              episode.number >= 0,
              duration.isFinite,
              duration > 0,
              var components = URLComponents(url: Self.endpoint, resolvingAgainstBaseURL: false) else {
            throw AniSkipClientError.invalidRequest
        }

        components.path += "/\(episode.malID)/\(episode.number)"
        // episodeLength=0 returns every submission; the closest length per type is chosen below. Passing the stream
        // length instead makes AniSkip drop submissions timed against a slightly different release.
        components.queryItems = [
            URLQueryItem(name: "types", value: AniSkipSegment.Kind.intro.rawValue),
            URLQueryItem(name: "types", value: AniSkipSegment.Kind.outro.rawValue),
            URLQueryItem(name: "episodeLength", value: "0")
        ]
        guard let url = components.url else { throw AniSkipClientError.invalidRequest }

        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpShouldHandleCookies = false

        let (data, response) = try await requestData(request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw AniSkipClientError.invalidResponse
        }
        if httpResponse.statusCode == 404 { return [] }
        guard httpResponse.statusCode == 200 else {
            throw AniSkipClientError.httpStatus(httpResponse.statusCode)
        }

        let envelope = try JSONDecoder().decode(AniSkipEnvelope.self, from: data)
        guard envelope.found else { return [] }

        var closest: [AniSkipSegment.Kind: (difference: Double, segment: AniSkipSegment)] = [:]
        for result in envelope.results {
            guard let kind = result.kind,
                  let start = result.start,
                  let end = result.end,
                  let episodeLength = result.episodeLength,
                  episodeLength.isFinite,
                  start.isFinite,
                  end.isFinite,
                  start >= 0,
                  start < end,
                  end <= duration else {
                continue
            }
            let difference = abs(episodeLength - duration)
            guard difference <= Self.durationTolerance else { continue }
            if let current = closest[kind], current.difference <= difference { continue }
            closest[kind] = (difference, AniSkipSegment(kind: kind, start: start, end: end))
        }
        return [AniSkipSegment.Kind.intro, .outro].compactMap { closest[$0]?.segment }
    }
}

nonisolated enum AniSkipClientError: Error {
    case invalidRequest
    case invalidResponse
    case httpStatus(Int)
}

private nonisolated struct AniSkipEnvelope: Decodable {
    let found: Bool
    let results: [AniSkipResult]
}

private nonisolated struct AniSkipResult: Decodable {
    private enum CodingKeys: String, CodingKey {
        case interval
        case skipType
        case episodeLength
    }

    let kind: AniSkipSegment.Kind?
    let start: Double?
    let end: Double?
    let episodeLength: Double?

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = (try? container.decode(String.self, forKey: .skipType)).flatMap(AniSkipSegment.Kind.init(rawValue:))
        episodeLength = try? container.decode(Double.self, forKey: .episodeLength)

        if let interval = try? container.nestedContainer(keyedBy: IntervalKeys.self, forKey: .interval) {
            start = try? interval.decode(Double.self, forKey: .startTime)
            end = try? interval.decode(Double.self, forKey: .endTime)
        } else {
            start = nil
            end = nil
        }
    }

    private enum IntervalKeys: String, CodingKey {
        case startTime
        case endTime
    }
}
