import Foundation

/// Jimaku: AniList-native, Japanese-first subtitles. The user's key goes in `Authorization` with no Bearer prefix.
///
/// Episode matching is best-effort on Jimaku's side, so candidates leave `episode` as `.unknown`. The finder parses the
/// episode from the file name again before ranking.
nonisolated struct JimakuProvider: SubtitleProvider {
    static let host = "jimaku.cc"
    /// Jimaku's own upload ceiling. Larger files are dropped from search results.
    static let maxListedFileSize: Int64 = 16 * 1024 * 1024
    static let textFetchLimit = 4 * 1024 * 1024
    static let archiveFetchLimit = 16 * 1024 * 1024
    /// Extensions that are bitmap or sidecar formats without a text representation. They are not listed.
    static let unlistedExtensions: Set<String> = ["sub", "sup", "idx"]

    let id = SubtitleProviderID.jimaku
    let capabilities: SubtitleProviderCapabilities = [.search, .seriesLookup, .requiresCredential, .needsAniListID]

    private let http: SubtitleProviderHTTP

    init(gate: SubtitleRateGate = SubtitleRateGate(), requestData: @escaping SubtitleProviderHTTP.RequestData) {
        http = SubtitleProviderHTTP(
            allowedHosts: [Self.host],
            authorizedHosts: [Self.host],
            gate: gate,
            requestData: requestData
        )
    }

    func search(_ query: SubtitleProviderQuery, credential: SubtitleCredential?) async throws -> [SubtitleCandidate] {
        let key = try Self.key(credential)
        let entryID: Int
        if let seriesKey = query.seriesKey {
            entryID = try Self.entryID(from: seriesKey)
        } else {
            guard let series = query.series, let resolved = try await resolveEntryID(for: series, key: key) else { return [] }
            entryID = resolved
        }
        let files = try await fileList(entryID: entryID, episode: query.episode.number, key: key)
        return files.enumerated().compactMap { index, file in
            Self.candidate(from: file, index: index, entryID: entryID)
        }
    }

    /// Resolves the Jimaku entry for a series by title, so the finder can store the key for later searches.
    func seriesKey(for series: SeriesIdentity, credential: SubtitleCredential?) async throws -> ProviderSeriesKey? {
        let key = try Self.key(credential)
        guard let entryID = try await resolveEntryID(for: series, key: key) else { return nil }
        return ProviderSeriesKey(provider: .jimaku, value: String(entryID))
    }

    func fetch(_ candidate: SubtitleCandidate, credential: SubtitleCredential?) async throws -> SubtitlePayload {
        let key = try Self.key(credential)
        guard candidate.provider == .jimaku, case let .url(url) = candidate.fetch else {
            throw SubtitleProviderError.invalidRequest
        }
        if case .unsupported = candidate.format {
            throw SubtitleProviderError.unsupportedFormat
        }
        let limit = candidate.format == .zip || candidate.format == .gzip ? Self.archiveFetchLimit : Self.textFetchLimit
        let bytes = try await http.get(url, authorization: key, accept: nil, limit: limit)
        return SubtitlePayload(candidate: candidate, bytes: bytes)
    }

    // MARK: - Requests

    /// AniList ID first: exactly one entry wins, more than one is ambiguous and stops the lookup. Only zero entries
    /// falls back to title search, which takes the first of the primary and two alternate titles to return exactly one entry.
    private func resolveEntryID(for series: SeriesIdentity, key: String) async throws -> Int? {
        let byAniList = try await searchEntries(
            query: [URLQueryItem(name: "anilist_id", value: String(series.aniListID))],
            key: key
        )
        switch byAniList.count {
        case 1:
            return byAniList[0].id
        case 0:
            break
        default:
            return nil
        }
        for title in series.titles.prefix(3) {
            let entries = try await searchEntries(query: [URLQueryItem(name: "query", value: title)], key: key)
            if entries.count == 1 {
                return entries[0].id
            }
        }
        return nil
    }

    private func searchEntries(query: [URLQueryItem], key: String) async throws -> [JimakuEntryDTO] {
        let url = try Self.url(path: "/api/entries/search", query: query + [
            URLQueryItem(name: "anime", value: "true")
        ])
        let data = try await http.get(url, authorization: key, accept: "application/json", limit: SubtitleProviderHTTP.searchResponseLimit)
        return try SubtitleProviderJSON.decode([JimakuEntryDTO].self, from: data)
    }

    private func fileList(entryID: Int, episode: Int, key: String) async throws -> [JimakuFileDTO] {
        let url = try Self.url(path: "/api/entries/\(entryID)/files", query: [
            URLQueryItem(name: "episode", value: String(episode))
        ])
        let data = try await http.get(url, authorization: key, accept: "application/json", limit: SubtitleProviderHTTP.searchResponseLimit)
        return try SubtitleProviderJSON.decode([JimakuFileDTO].self, from: data)
    }

    // MARK: - Mapping

    private static func candidate(from file: JimakuFileDTO, index: Int, entryID: Int) -> SubtitleCandidate? {
        guard file.size <= maxListedFileSize,
              let url = URL(string: file.url),
              let host = SubtitleProviderHTTP.exactHost(of: url), host == Self.host else {
            return nil
        }
        let ext = URL(fileURLWithPath: file.name).pathExtension.lowercased()
        guard !unlistedExtensions.contains(ext) else { return nil }

        let languages = languageTags(in: file.name)
        let language = languages.first ?? .japanese
        let evidence: LanguageEvidence = languages.isEmpty ? .assumed : .fileName
        let flags: SubtitleFlags = languages.count >= 2 ? [.dualLanguage] : []

        return SubtitleCandidate(
            id: SubtitleCandidateID(provider: .jimaku, value: "\(entryID)/\(index)"),
            provider: .jimaku,
            displayName: file.name,
            language: language,
            languageEvidence: evidence,
            format: SubtitleFormat(fileExtension: ext),
            episode: .unknown,
            flags: flags,
            downloadCount: nil,
            fetch: .url(url),
            providerScore: nil
        )
    }

    /// Distinct language tags found in a file name, in order of appearance. `en`, `eng`, `[ENG]` mean English.
    static func languageTags(in name: String) -> [SubtitleLanguage] {
        var result: [SubtitleLanguage] = []
        for token in name.lowercased().split(whereSeparator: { !$0.isLetter }) {
            guard let language = languageTable[String(token)], !result.contains(language) else { continue }
            result.append(language)
        }
        return result
    }

    private static let languageTable: [String: SubtitleLanguage] = [
        "ja": .japanese,
        "jpn": .japanese,
        "jp": .japanese,
        "en": .english,
        "eng": .english,
        "chs": SubtitleLanguage(code: "zh", script: "Hans"),
        "cht": SubtitleLanguage(code: "zh", script: "Hant"),
        "chi": SubtitleLanguage(code: "zh"),
        "zho": SubtitleLanguage(code: "zh"),
        "cn": SubtitleLanguage(code: "zh")
    ]

    private static func entryID(from seriesKey: ProviderSeriesKey) throws -> Int {
        guard seriesKey.provider == .jimaku, let value = Int(seriesKey.value), value >= 0 else {
            throw SubtitleProviderError.invalidRequest
        }
        return value
    }

    private static func key(_ credential: SubtitleCredential?) throws -> String {
        guard let credential else { throw SubtitleProviderError.unauthorized }
        guard credential.provider == .jimaku else { throw SubtitleProviderError.invalidRequest }
        let secret = credential.secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !secret.isEmpty else { throw SubtitleProviderError.unauthorized }
        return secret
    }

    private static func url(path: String, query: [URLQueryItem]) throws -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = path
        components.queryItems = query
        guard let url = components.url else { throw SubtitleProviderError.invalidRequest }
        return url
    }
}

private nonisolated struct JimakuEntryDTO: Decodable, Sendable {
    let id: Int
}

private nonisolated struct JimakuFileDTO: Decodable, Sendable {
    let url: String
    let name: String
    let size: Int64
}
