import Foundation

/// OpenSubtitles: subtitles from `api.opensubtitles.com`. Searches and downloads use the signed-in account's token when
/// one is available and run anonymously otherwise. The API returns a one-time link that must resolve to an
/// OpenSubtitles host before it is fetched.
nonisolated struct OpenSubtitlesProvider: SubtitleProvider {
    static let fetchLimit = 4 * 1024 * 1024
    static let maxAlternateTitles = 3
    static let linkHostSuffixes = [".opensubtitles.com", ".opensubtitles.org"]

    let id = SubtitleProviderID.opensubtitles
    let capabilities: SubtitleProviderCapabilities = [.search, .searchesByTitle]

    private let session: OpenSubtitlesSession

    init(session: OpenSubtitlesSession) {
        self.session = session
    }

    func search(_ query: SubtitleProviderQuery, credential: SubtitleCredential?) async throws -> [SubtitleCandidate] {
        for title in Self.searchTitles(for: query) {
            let items = Self.searchItems(title: title, query: query)
            let data = try await send(limit: SubtitleProviderHTTP.searchResponseLimit) {
                try session.apiRequest("subtitles", query: items, bearer: $0)
            }
            let response = try SubtitleProviderJSON.decode(OpenSubtitlesSearchResponse.self, from: data)
            let candidates = (response.data ?? []).flatMap { Self.candidates(from: $0, query: query) }
            if !candidates.isEmpty {
                return candidates
            }
        }
        return []
    }

    func fetch(_ candidate: SubtitleCandidate, credential: SubtitleCredential?) async throws -> SubtitlePayload {
        guard candidate.provider == .opensubtitles else { throw SubtitleProviderError.invalidRequest }
        guard case let .providerFile(fileRef) = candidate.fetch, let fileID = Int(fileRef), fileID > 0 else {
            throw SubtitleProviderError.invalidRequest
        }
        guard candidate.format.isTextSubtitle else { throw SubtitleProviderError.unsupportedFormat }

        let body = try JSONEncoder().encode(OpenSubtitlesDownloadBody(fileID: fileID))
        let data: Data
        do {
            data = try await send(limit: SubtitleProviderHTTP.searchResponseLimit) {
                try session.apiRequest("download", method: "POST", body: body, bearer: $0)
            }
        } catch SubtitleProviderError.httpStatus(406) {
            throw SubtitleProviderError.quotaExceeded
        }
        let response = try SubtitleProviderJSON.decode(OpenSubtitlesDownloadResponse.self, from: data)

        guard let link = response.link, let url = URL(string: link), url.scheme == "https",
              let host = SubtitleProviderHTTP.exactHost(of: url),
              Self.linkHostSuffixes.contains(where: { host.hasSuffix($0) }) else {
            throw SubtitleProviderError.transportRefused
        }
        let downloader = SubtitleProviderHTTP(
            allowedHosts: [host],
            authorizedHosts: [],
            gate: session.http.gate,
            userAgent: session.http.userAgent,
            requestData: session.http.requestData
        )
        let bytes = try await downloader.get(url, authorization: nil, accept: nil, limit: Self.fetchLimit)
        return SubtitlePayload(candidate: candidate, bytes: bytes)
    }

    /// Sends with the stored account's token when one is available. A token the server rejects is dropped, and the
    /// request is retried once anonymously. An anonymous 401 surfaces as `.unauthorized`.
    private func send(limit: Int, _ build: (String?) throws -> URLRequest) async throws -> Data {
        let token = await session.bearerToken()
        do {
            return try await session.http.perform(build(token), limit: limit)
        } catch SubtitleProviderError.unauthorized {
            guard let token else { throw SubtitleProviderError.unauthorized }
            await session.discardToken(token)
            return try await session.http.perform(build(nil), limit: limit)
        }
    }

    // MARK: - Requests

    /// The primary title and up to `maxAlternateTitles` further usable alternates. Blank and repeated titles are
    /// dropped before counting, so they never use up a slot.
    private static func searchTitles(for query: SubtitleProviderQuery) -> [String] {
        var seen = Set<String>()
        var titles: [String] = []
        for raw in [query.title] + query.alternateTitles {
            let title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, seen.insert(title.lowercased()).inserted else { continue }
            titles.append(title)
            if titles.count == 1 + maxAlternateTitles { break }
        }
        return titles
    }

    /// OpenSubtitles redirects any request whose parameters are unsorted or whose values are not lowercase, so items
    /// are built lowercase and sorted by name.
    private static func searchItems(title: String, query: SubtitleProviderQuery) -> [URLQueryItem] {
        let isMovie = query.series?.format == .movie
        var items = [
            URLQueryItem(name: "query", value: title.lowercased()),
            URLQueryItem(name: "type", value: isMovie ? "movie" : "episode"),
            URLQueryItem(name: "order_by", value: "download_count"),
            URLQueryItem(name: "order_direction", value: "desc")
        ]
        if !isMovie {
            items.append(URLQueryItem(name: "episode_number", value: String(query.episode.number)))
            if let season = query.episode.season {
                items.append(URLQueryItem(name: "season_number", value: String(season)))
            }
        }
        let languages = Set(query.languages.flatMap(languageCodes)).sorted().joined(separator: ",")
        if !languages.isEmpty {
            items.append(URLQueryItem(name: "languages", value: languages))
        }
        return items.sorted { $0.name < $1.name }
    }

    /// OpenSubtitles splits Portuguese and Chinese by region; a bare preference asks for both variants.
    static func languageCodes(_ language: SubtitleLanguage) -> [String] {
        switch language.code {
        case "pt":
            switch language.region {
            case "BR": return ["pt-br"]
            case "PT": return ["pt-pt"]
            default: return ["pt-br", "pt-pt"]
            }
        case "zh":
            if language.script == "Hant" || ["TW", "HK", "MO"].contains(language.region ?? "") { return ["zh-tw"] }
            if language.script == "Hans" || ["CN", "SG"].contains(language.region ?? "") { return ["zh-cn"] }
            return ["zh-cn", "zh-tw"]
        default:
            return [language.code]
        }
    }

    // MARK: - Candidates

    private static func candidates(from result: OpenSubtitlesSearchResult, query: SubtitleProviderQuery) -> [SubtitleCandidate] {
        let attributes = result.attributes
        let language = attributes.language.flatMap { SubtitleLanguage(tag: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let episode = episodeMatch(attributes.featureDetails, query: query)
        let flags = subtitleFlags(attributes)
        let showTitle = featureTitle(attributes.featureDetails)
        let release = attributes.release?.trimmingCharacters(in: .whitespacesAndNewlines)

        return (attributes.files ?? []).compactMap { file -> SubtitleCandidate? in
            guard let fileID = file.fileID, fileID > 0 else { return nil }
            let fileName = file.fileName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !fileName.isEmpty else { return nil }
            let subtitleFormat = format(fileName: fileName)
            guard subtitleFormat.isTextSubtitle else { return nil }
            let displayName = release.flatMap { $0.isEmpty ? nil : $0 } ?? fileName
            var candidate = SubtitleCandidate(
                id: SubtitleCandidateID(provider: .opensubtitles, value: String(fileID)),
                provider: .opensubtitles,
                displayName: displayName,
                language: language,
                languageEvidence: language == nil ? .assumed : .provider,
                format: subtitleFormat,
                episode: episode,
                flags: flags,
                downloadCount: attributes.downloadCount,
                fetch: .providerFile(id: String(fileID)),
                providerScore: nil
            )
            candidate.featureTitle = showTitle
            candidate.duplicateKey = attributes.legacySubtitleID.map { "opensubtitles:\($0)" }
            return candidate
        }
    }

    private static func format(fileName: String) -> SubtitleFormat {
        let fileExtension = URL(fileURLWithPath: fileName).pathExtension.lowercased()
        return SubtitleFormat(fileExtension: fileExtension.isEmpty ? "srt" : fileExtension)
    }

    private static func subtitleFlags(_ attributes: OpenSubtitlesSearchAttributes) -> SubtitleFlags {
        var flags: SubtitleFlags = []
        if attributes.hearingImpaired == true {
            flags.insert(.hearingImpaired)
        }
        if attributes.foreignPartsOnly == true {
            flags.insert(.forced)
        }
        return flags
    }

    private static func featureTitle(_ details: OpenSubtitlesFeatureDetails?) -> String? {
        let title = details?.parentTitle ?? details?.title
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func episodeMatch(_ details: OpenSubtitlesFeatureDetails?, query: SubtitleProviderQuery) -> EpisodeMatch {
        if query.series?.format == .movie {
            return .exact
        }
        guard let number = details?.episodeNumber else { return .unknown }
        if number != query.episode.number {
            return .mismatch
        }
        if let season = query.episode.season, let candidateSeason = details?.seasonNumber, candidateSeason != season {
            return .mismatch
        }
        return .exact
    }
}

private nonisolated struct OpenSubtitlesSearchResponse: Decodable {
    let data: [OpenSubtitlesSearchResult]?
}

private nonisolated struct OpenSubtitlesSearchResult: Decodable {
    let attributes: OpenSubtitlesSearchAttributes
}

private nonisolated struct OpenSubtitlesSearchAttributes: Decodable {
    let language: String?
    let downloadCount: Int?
    let hearingImpaired: Bool?
    let foreignPartsOnly: Bool?
    let release: String?
    let files: [OpenSubtitlesSearchFile]?
    let featureDetails: OpenSubtitlesFeatureDetails?
    let legacySubtitleID: Int?

    enum CodingKeys: String, CodingKey {
        case language
        case downloadCount = "download_count"
        case hearingImpaired = "hearing_impaired"
        case foreignPartsOnly = "foreign_parts_only"
        case release
        case files
        case featureDetails = "feature_details"
        case legacySubtitleID = "legacy_subtitle_id"
    }
}

private nonisolated struct OpenSubtitlesSearchFile: Decodable {
    let fileID: Int?
    let fileName: String?

    enum CodingKeys: String, CodingKey {
        case fileID = "file_id"
        case fileName = "file_name"
    }
}

private nonisolated struct OpenSubtitlesFeatureDetails: Decodable {
    let title: String?
    let parentTitle: String?
    let episodeNumber: Int?
    let seasonNumber: Int?

    enum CodingKeys: String, CodingKey {
        case title
        case parentTitle = "parent_title"
        case episodeNumber = "episode_number"
        case seasonNumber = "season_number"
    }
}

private nonisolated struct OpenSubtitlesDownloadBody: Encodable {
    let fileID: Int

    enum CodingKeys: String, CodingKey {
        case fileID = "file_id"
    }
}

private nonisolated struct OpenSubtitlesDownloadResponse: Decodable {
    let link: String?
}
