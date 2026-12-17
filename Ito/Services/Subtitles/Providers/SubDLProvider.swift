import Foundation

/// SubDL: multi-language subtitles from `api.subdl.com`. API requests carry `Authorization: Bearer <key>`; the key is
/// never placed in a URL. Download links are checked against `dl.subdl.com` and receive the key only as `X-API-Key`.
///
/// The v2 example bodies are not published, so every response field is decoded leniently: optional, and accepted as
/// either a string or a number where the API may use either.
nonisolated struct SubDLProvider: SubtitleProvider {
    static let apiHost = "api.subdl.com"
    static let downloadHost = "dl.subdl.com"
    static let textFetchLimit = 4 * 1024 * 1024
    static let archiveFetchLimit = 16 * 1024 * 1024
    /// The title-search bounds documented by SubDL.
    static let minimumTitleLength = 2
    static let movieSearchLimit = 10
    /// Language names the API may send instead of a code, mapped to lowercase ISO 639-1 codes.
    static let languageNames: [String: String] = [
        "english": "en",
        "japanese": "ja",
        "spanish": "es",
        "french": "fr",
        "german": "de",
        "portuguese": "pt",
        "italian": "it",
        "russian": "ru",
        "chinese": "zh",
        "korean": "ko",
        "arabic": "ar"
    ]

    let id = SubtitleProviderID.subdl
    let capabilities: SubtitleProviderCapabilities = [.search, .seriesLookup, .requiresCredential, .searchesByTitle]

    private let http: SubtitleProviderHTTP

    init(gate: SubtitleRateGate = SubtitleRateGate(), requestData: @escaping SubtitleProviderHTTP.RequestData) {
        http = SubtitleProviderHTTP(
            allowedHosts: [Self.apiHost, Self.downloadHost],
            authorizedHosts: [Self.apiHost, Self.downloadHost],
            gate: gate,
            requestData: requestData
        )
    }

    func search(_ query: SubtitleProviderQuery, credential: SubtitleCredential?) async throws -> [SubtitleCandidate] {
        let key = try Self.key(credential)
        let movieID: String
        if let seriesKey = query.seriesKey {
            movieID = try Self.movieID(from: seriesKey)
        } else {
            let titles = query.series?.titles ?? [query.title] + query.alternateTitles
            guard let resolved = try await resolveMovieID(titles: titles, key: key) else { return [] }
            movieID = resolved
        }
        let subtitles = try await subtitleList(movieID: movieID, query: query, key: key)
        return subtitles.enumerated().flatMap { subtitleIndex, subtitle in
            Self.candidates(from: subtitle, subtitleIndex: subtitleIndex, requestedEpisode: query.episode.number)
        }
    }

    /// Resolves the SubDL movie id for a series by title, so the finder can store the key for later searches.
    func seriesKey(for series: SeriesIdentity, credential: SubtitleCredential?) async throws -> ProviderSeriesKey? {
        let key = try Self.key(credential)
        guard let movieID = try await resolveMovieID(titles: series.titles, key: key) else { return nil }
        return ProviderSeriesKey(provider: .subdl, value: movieID)
    }

    func fetch(_ candidate: SubtitleCandidate, credential: SubtitleCredential?) async throws -> SubtitlePayload {
        let key = try Self.key(credential)
        guard candidate.provider == .subdl else { throw SubtitleProviderError.invalidRequest }
        if case .unsupported = candidate.format {
            throw SubtitleProviderError.unsupportedFormat
        }
        let limit = candidate.format == .zip ? Self.archiveFetchLimit : Self.textFetchLimit
        let bytes: Data
        switch candidate.fetch {
        case let .url(url):
            guard SubtitleProviderHTTP.exactHost(of: url) == Self.downloadHost else {
                throw SubtitleProviderError.invalidRequest
            }
            bytes = try await http.get(url, authorization: key, keyHeader: "X-API-Key", accept: nil, limit: limit)
        case let .subdlFile(fileID):
            let url = try Self.downloadURL(fileID: fileID, format: candidate.format == .zip ? "zip" : "file")
            bytes = try await http.get(url, authorization: Self.bearer(key), accept: nil, limit: limit)
        case .providerFile:
            throw SubtitleProviderError.invalidRequest
        }
        return SubtitlePayload(candidate: candidate, bytes: bytes)
    }

    // MARK: - Requests

    private func resolveMovieID(titles: [String], key: String) async throws -> String? {
        for title in titles.prefix(3) {
            let term = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard term.count >= Self.minimumTitleLength else { continue }
            let url = try Self.apiURL("/api/v2/movies/search", items: [
                URLQueryItem(name: "q", value: term),
                URLQueryItem(name: "type", value: "tv"),
            URLQueryItem(name: "limit", value: String(Self.movieSearchLimit))
            ])
            let data = try await http.get(
                url,
                authorization: Self.bearer(key),
                accept: "application/json",
                limit: SubtitleProviderHTTP.searchResponseLimit
            )
            let response = try SubtitleProviderJSON.decode(SubDLMovieSearchDTO.self, from: data)
            for movie in response.results ?? [] {
                if let movieID = movie.sdID?.text, Self.isValidID(movieID) {
                    return movieID
                }
            }
        }
        return nil
    }

    private func subtitleList(movieID: String, query: SubtitleProviderQuery, key: String) async throws -> [SubDLSubtitleDTO] {
        var items = [
            URLQueryItem(name: "sd_id", value: movieID),
            URLQueryItem(name: "episode", value: String(query.episode.number))
        ]
        let languages = query.languages.map(\.code).joined(separator: ",")
        if !languages.isEmpty {
            items.append(URLQueryItem(name: "languages", value: languages))
        }
        if let season = query.episode.season {
            items.append(URLQueryItem(name: "season", value: String(season)))
        }
        let url = try Self.apiURL("/api/v2/subtitles/search", items: items)
        let data = try await http.get(
            url,
            authorization: Self.bearer(key),
            accept: "application/json",
            limit: SubtitleProviderHTTP.searchResponseLimit
        )
        let response = try SubtitleProviderJSON.decode(SubDLSubtitleSearchDTO.self, from: data)
        return response.subtitles ?? response.results ?? []
    }

    // MARK: - Candidates

    private static func candidates(from subtitle: SubDLSubtitleDTO, subtitleIndex: Int, requestedEpisode: Int) -> [SubtitleCandidate] {
        let drafts: [SubDLDraft?]
        if let files = subtitle.unpackFiles, !files.isEmpty {
            drafts = files.enumerated().map { fileIndex, file in
                packDraft(file, subtitle: subtitle, index: "\(subtitleIndex)/\(fileIndex)", requestedEpisode: requestedEpisode)
            }
        } else {
            drafts = [subtitleDraft(subtitle, index: "\(subtitleIndex)", requestedEpisode: requestedEpisode)]
        }
        return drafts.compactMap { $0 }.map(candidate)
    }

    /// A file inside a pack. Its own url is the download; the file must resolve to the download host.
    private static func packDraft(
        _ file: SubDLUnpackFileDTO,
        subtitle: SubDLSubtitleDTO,
        index: String,
        requestedEpisode: Int
    ) -> SubDLDraft? {
        guard let url = downloadFileURL(file.url?.text) else { return nil }
        let name = file.name?.text ?? file.releaseName?.text ?? subtitle.releaseName?.text ?? subtitle.name?.text ?? ""
        return SubDLDraft(
            index: index,
            displayName: name,
            format: format(declared: file.format?.text, fileName: name),
            language: file.language?.text ?? subtitle.language?.text ?? subtitle.lang?.text,
            hearingImpaired: (file.hi ?? subtitle.hi)?.flag ?? false,
            episode: episodeMatch(
                requested: requestedEpisode,
                episode: file.episode?.integer ?? subtitle.episode?.integer,
                from: subtitle.episodeFrom?.integer,
                end: subtitle.episodeEnd?.integer
            ),
            fetch: .url(url)
        )
    }

    /// A subtitle without unpacked files. It is fetched by its id, as a single file or as a zip.
    private static func subtitleDraft(_ subtitle: SubDLSubtitleDTO, index: String, requestedEpisode: Int) -> SubDLDraft? {
        guard let fileID = subtitle.nID?.text, isValidID(fileID) else { return nil }
        let name = subtitle.name?.text ?? subtitle.releaseName?.text ?? ""
        return SubDLDraft(
            index: index,
            displayName: name,
            format: format(declared: nil, fileName: name),
            language: subtitle.language?.text ?? subtitle.lang?.text,
            hearingImpaired: subtitle.hi?.flag ?? false,
            episode: episodeMatch(
                requested: requestedEpisode,
                episode: subtitle.episode?.integer,
                from: subtitle.episodeFrom?.integer,
                end: subtitle.episodeEnd?.integer
            ),
            fetch: .subdlFile(id: fileID)
        )
    }

    private static func candidate(_ draft: SubDLDraft) -> SubtitleCandidate {
        SubtitleCandidate(
            id: SubtitleCandidateID(provider: .subdl, value: draft.index),
            provider: .subdl,
            displayName: draft.displayName,
            language: subtitleLanguage(from: draft.language),
            languageEvidence: .provider,
            format: draft.format,
            episode: draft.episode,
            flags: draft.hearingImpaired ? [.hearingImpaired] : [],
            downloadCount: nil,
            fetch: draft.fetch,
            providerScore: nil
        )
    }

    /// Accepts a two- or three-letter code, or a known language name. Anything else yields no language.
    static func subtitleLanguage(from raw: String?) -> SubtitleLanguage? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !value.isEmpty else {
            return nil
        }
        if value.count == 2 || value.count == 3, value.allSatisfy(\.isLetter) {
            return SubtitleLanguage(code: value)
        }
        guard let code = languageNames[value] else { return nil }
        return SubtitleLanguage(code: code)
    }

    private static func format(declared: String?, fileName: String) -> SubtitleFormat {
        let declaredValue = declared.flatMap { $0.isEmpty ? nil : $0 }
        let value = declaredValue ?? URL(fileURLWithPath: fileName).pathExtension
        return SubtitleFormat(fileExtension: value.lowercased())
    }

    private static func episodeMatch(requested: Int, episode: Int?, from: Int?, end: Int?) -> EpisodeMatch {
        if let episode {
            return episode == requested ? .exact : .mismatch
        }
        if let from {
            return (from...max(from, end ?? from)).contains(requested) ? .exact : .mismatch
        }
        return .unknown
    }

    /// Resolves a pack file's url against the download host. Anything that does not resolve to it is dropped.
    private static func downloadFileURL(_ text: String?) -> URL? {
        guard let text, !text.isEmpty,
              let base = URL(string: "https://\(downloadHost)/"),
              let url = URL(string: text, relativeTo: base)?.absoluteURL,
              SubtitleProviderHTTP.exactHost(of: url) == downloadHost else {
            return nil
        }
        return url
    }

    // MARK: - Identifiers and URLs

    private static func key(_ credential: SubtitleCredential?) throws -> String {
        guard let credential else { throw SubtitleProviderError.unauthorized }
        guard credential.provider == .subdl else { throw SubtitleProviderError.invalidRequest }
        let secret = credential.secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !secret.isEmpty else { throw SubtitleProviderError.unauthorized }
        return secret
    }

    private static func bearer(_ key: String) -> String {
        "Bearer \(key)"
    }

    private static func movieID(from seriesKey: ProviderSeriesKey) throws -> String {
        guard seriesKey.provider == .subdl, isValidID(seriesKey.value) else {
            throw SubtitleProviderError.invalidRequest
        }
        return seriesKey.value
    }

    /// Identifiers from the API are alphanumeric with `-` or `_`. Anything else never reaches a URL path.
    private static func isValidID(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 64 && value.allSatisfy { character in
            character.isASCII && (character.isLetter || character.isNumber || character == "-" || character == "_")
        }
    }

    private static func apiURL(_ path: String, items: [URLQueryItem]) throws -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = apiHost
        components.path = path
        components.queryItems = items
        guard let url = components.url else { throw SubtitleProviderError.invalidRequest }
        return url
    }

    private static func downloadURL(fileID: String, format: String) throws -> URL {
        guard isValidID(fileID) else { throw SubtitleProviderError.invalidResponse }
        return try apiURL(
            "/api/v2/subtitles/\(fileID)/download",
            items: [URLQueryItem(name: "format", value: format)]
        )
    }
}

/// One subtitle before its candidate is built. Lets the pack and single-file paths share the construction.
private nonisolated struct SubDLDraft: Sendable {
    let index: String
    let displayName: String
    let format: SubtitleFormat
    let language: String?
    let hearingImpaired: Bool
    let episode: EpisodeMatch
    let fetch: SubtitleFetchDescriptor
}

/// A scalar the API may send as a string, a number or a boolean. Any other JSON shape decodes to `unknown`.
private nonisolated enum SubDLScalar: Decodable, Sendable {
    case text(String)
    case integer(Int)
    case flag(Bool)
    case unknown

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Int.self) {
            self = .integer(value)
        } else if let value = try? container.decode(Bool.self) {
            self = .flag(value)
        } else if let value = try? container.decode(String.self) {
            self = .text(value)
        } else {
            self = .unknown
        }
    }

    var text: String? {
        switch self {
        case let .text(value): return value
        case let .integer(value): return String(value)
        case .flag, .unknown: return nil
        }
    }

    var integer: Int? {
        switch self {
        case let .integer(value): return value
        case let .text(value): return Int(value)
        case .flag, .unknown: return nil
        }
    }

    var flag: Bool? {
        switch self {
        case let .flag(value): return value
        case let .integer(value): return value != 0
        case let .text(value): return ["true", "1", "yes"].contains(value.lowercased())
        case .unknown: return nil
        }
    }
}

private nonisolated struct SubDLMovieSearchDTO: Decodable, Sendable {
    let results: [SubDLMovieDTO]?
}

private nonisolated struct SubDLMovieDTO: Decodable, Sendable {
    let sdID: SubDLScalar?

    enum CodingKeys: String, CodingKey {
        case sdID = "sd_id"
    }
}

private nonisolated struct SubDLSubtitleSearchDTO: Decodable, Sendable {
    let subtitles: [SubDLSubtitleDTO]?
    let results: [SubDLSubtitleDTO]?
}

private nonisolated struct SubDLSubtitleDTO: Decodable, Sendable {
    let nID: SubDLScalar?
    let name: SubDLScalar?
    let releaseName: SubDLScalar?
    let hi: SubDLScalar?
    let episode: SubDLScalar?
    let episodeFrom: SubDLScalar?
    let episodeEnd: SubDLScalar?
    let language: SubDLScalar?
    let lang: SubDLScalar?
    let unpackFiles: [SubDLUnpackFileDTO]?

    enum CodingKeys: String, CodingKey {
        case nID = "n_id"
        case name
        case releaseName = "release_name"
        case hi
        case episode
        case episodeFrom = "episode_from"
        case episodeEnd = "episode_end"
        case language
        case lang
        case unpackFiles = "unpack_files"
    }
}

private nonisolated struct SubDLUnpackFileDTO: Decodable, Sendable {
    let name: SubDLScalar?
    let releaseName: SubDLScalar?
    let language: SubDLScalar?
    let format: SubDLScalar?
    let url: SubDLScalar?
    let hi: SubDLScalar?
    let episode: SubDLScalar?

    enum CodingKeys: String, CodingKey {
        case name
        case releaseName = "release_name"
        case language
        case format
        case url
        case hi
        case episode
    }
}
