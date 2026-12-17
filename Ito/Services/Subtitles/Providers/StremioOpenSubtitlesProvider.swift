import Foundation

/// OpenSubtitles through Stremio's public add-on endpoint. It needs no key. A search uses the IMDb id that ARM maps
/// from the AniList id, with Kometa's split-cour offsets applied. Without an AniList id, or when ARM has no IMDb id,
/// the title is matched on Cinemeta instead. Downloads are fetched only from `.strem.io` hosts.
nonisolated struct StremioOpenSubtitlesProvider: SubtitleProvider {
    static let apiHost = "opensubtitles-v3.strem.io"
    static let mappingHost = "arm.haglund.dev"
    static let titleHost = "v3-cinemeta.strem.io"
    static let downloadHostSuffix = ".strem.io"
    static let fetchLimit = 4 * 1024 * 1024
    /// Usable titles tried on the title path, in order. Blank and case-insensitive duplicate titles do not count.
    static let maximumTitles = 3
    static let defaultOffsetFileURL: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
        .appendingPathComponent("Subtitles/anime-episode-offsets.json")

    /// Stremio's `lang` codes: ISO 639-2 in both forms, plus OpenSubtitles' specials. Any other code is dropped.
    private static let languagesByCode: [String: SubtitleLanguage] = [
        "eng": SubtitleLanguage(code: "en"),
        "jpn": SubtitleLanguage(code: "ja"),
        "spa": SubtitleLanguage(code: "es"),
        "fre": SubtitleLanguage(code: "fr"),
        "fra": SubtitleLanguage(code: "fr"),
        "ger": SubtitleLanguage(code: "de"),
        "deu": SubtitleLanguage(code: "de"),
        "ita": SubtitleLanguage(code: "it"),
        "rus": SubtitleLanguage(code: "ru"),
        "ara": SubtitleLanguage(code: "ar"),
        "kor": SubtitleLanguage(code: "ko"),
        "ind": SubtitleLanguage(code: "id"),
        "tur": SubtitleLanguage(code: "tr"),
        "pol": SubtitleLanguage(code: "pl"),
        "dut": SubtitleLanguage(code: "nl"),
        "nld": SubtitleLanguage(code: "nl"),
        "swe": SubtitleLanguage(code: "sv"),
        "fin": SubtitleLanguage(code: "fi"),
        "dan": SubtitleLanguage(code: "da"),
        "nor": SubtitleLanguage(code: "no"),
        "cze": SubtitleLanguage(code: "cs"),
        "ces": SubtitleLanguage(code: "cs"),
        "gre": SubtitleLanguage(code: "el"),
        "ell": SubtitleLanguage(code: "el"),
        "heb": SubtitleLanguage(code: "he"),
        "hun": SubtitleLanguage(code: "hu"),
        "rum": SubtitleLanguage(code: "ro"),
        "ron": SubtitleLanguage(code: "ro"),
        "tha": SubtitleLanguage(code: "th"),
        "vie": SubtitleLanguage(code: "vi"),
        "ukr": SubtitleLanguage(code: "uk"),
        "may": SubtitleLanguage(code: "ms"),
        "msa": SubtitleLanguage(code: "ms"),
        "per": SubtitleLanguage(code: "fa"),
        "fas": SubtitleLanguage(code: "fa"),
        "hin": SubtitleLanguage(code: "hi"),
        "bul": SubtitleLanguage(code: "bg"),
        "hrv": SubtitleLanguage(code: "hr"),
        "srp": SubtitleLanguage(code: "sr"),
        "slv": SubtitleLanguage(code: "sl"),
        "slo": SubtitleLanguage(code: "sk"),
        "slk": SubtitleLanguage(code: "sk"),
        "est": SubtitleLanguage(code: "et"),
        "lav": SubtitleLanguage(code: "lv"),
        "lit": SubtitleLanguage(code: "lt"),
        "cat": SubtitleLanguage(code: "ca"),
        "baq": SubtitleLanguage(code: "eu"),
        "eus": SubtitleLanguage(code: "eu"),
        "glg": SubtitleLanguage(code: "gl"),
        "ice": SubtitleLanguage(code: "is"),
        "isl": SubtitleLanguage(code: "is"),
        "tgl": SubtitleLanguage(code: "tl"),
        "fil": SubtitleLanguage(code: "tl"),
        "bos": SubtitleLanguage(code: "bs"),
        "alb": SubtitleLanguage(code: "sq"),
        "sqi": SubtitleLanguage(code: "sq"),
        "geo": SubtitleLanguage(code: "ka"),
        "kat": SubtitleLanguage(code: "ka"),
        "arm": SubtitleLanguage(code: "hy"),
        "hye": SubtitleLanguage(code: "hy"),
        "mac": SubtitleLanguage(code: "mk"),
        "mkd": SubtitleLanguage(code: "mk"),
        "ben": SubtitleLanguage(code: "bn"),
        "urd": SubtitleLanguage(code: "ur"),
        "tam": SubtitleLanguage(code: "ta"),
        "tel": SubtitleLanguage(code: "te"),
        "mal": SubtitleLanguage(code: "ml"),
        "mon": SubtitleLanguage(code: "mn"),
        "kaz": SubtitleLanguage(code: "kk"),
        "aze": SubtitleLanguage(code: "az"),
        "uzb": SubtitleLanguage(code: "uz"),
        "bur": SubtitleLanguage(code: "my"),
        "mya": SubtitleLanguage(code: "my"),
        "khm": SubtitleLanguage(code: "km"),
        "nep": SubtitleLanguage(code: "ne"),
        "pob": SubtitleLanguage(code: "pt", region: "BR"),
        "por": SubtitleLanguage(code: "pt"),
        "spn": SubtitleLanguage(code: "es", region: "419"),
        "zht": SubtitleLanguage(code: "zh", script: "Hant"),
        "chi": SubtitleLanguage(code: "zh", script: "Hans"),
        "zho": SubtitleLanguage(code: "zh", script: "Hans"),
        "ze": SubtitleLanguage(code: "zh")
    ]

    let id = SubtitleProviderID.openSubtitlesStremio
    let capabilities: SubtitleProviderCapabilities = [.search, .searchesByTitle]

    private let http: SubtitleProviderHTTP
    private let mappings: AnimeIDMappingCache
    private let titleIDs: CinemetaTitleCache
    private let offsets: AnimeEpisodeOffsetStore

    init(
        gate: SubtitleRateGate = SubtitleRateGate(),
        requestData: @escaping SubtitleProviderHTTP.RequestData,
        offsetFileURL: URL? = nil
    ) {
        let http = SubtitleProviderHTTP(
            allowedHosts: [Self.apiHost, Self.mappingHost, Self.titleHost, AnimeEpisodeOffsetStore.sourceHost],
            authorizedHosts: [],
            gate: gate,
            requestData: requestData
        )
        self.http = http
        mappings = AnimeIDMappingCache(http: http)
        titleIDs = CinemetaTitleCache(http: http)
        offsets = AnimeEpisodeOffsetStore(http: http, fileURL: offsetFileURL)
    }

    func search(_ query: SubtitleProviderQuery, credential: SubtitleCredential?) async throws -> [SubtitleCandidate] {
        if let series = query.series, let mapping = try await mappings.mapping(forAniListID: series.aniListID) {
            let isMovie = series.format == .movie || mapping.isMovie
            let lookup: StremioLookup
            if isMovie {
                lookup = StremioLookup(season: mapping.season, episode: query.episode.number, trusted: true, isMovie: true)
            } else {
                lookup = await episodeLookup(aniListID: series.aniListID, mapping: mapping, episode: query.episode.number)
            }
            return try await searchRows(imdbID: mapping.imdbID, lookup: lookup, query: query, featureTitle: nil)
        }
        return try await searchByTitle(query)
    }

    func fetch(_ candidate: SubtitleCandidate, credential: SubtitleCredential?) async throws -> SubtitlePayload {
        guard candidate.provider == .openSubtitlesStremio else { throw SubtitleProviderError.invalidRequest }
        guard case let .url(url) = candidate.fetch, let host = Self.downloadHost(of: url) else {
            throw SubtitleProviderError.invalidRequest
        }
        guard candidate.format.isTextSubtitle else { throw SubtitleProviderError.unsupportedFormat }
        let downloader = SubtitleProviderHTTP(
            allowedHosts: [host],
            authorizedHosts: [],
            gate: http.gate,
            userAgent: http.userAgent,
            requestData: http.requestData
        )
        let bytes = try await downloader.get(url, authorization: nil, accept: nil, limit: Self.fetchLimit)
        return SubtitlePayload(candidate: candidate, bytes: bytes)
    }

    // MARK: - Title path

    /// Tries each usable title in order. The first one with a Cinemeta match wins. Its season comes from the title.
    private func searchByTitle(_ query: SubtitleProviderQuery) async throws -> [SubtitleCandidate] {
        for title in Self.titleSearches(for: query) {
            guard let imdbID = try await titleIDs.imdbID(forNormalizedTitle: title.normalizedTitle) else { continue }
            let lookup = StremioLookup(season: title.season, episode: query.episode.number, trusted: true, isMovie: false)
            return try await searchRows(imdbID: imdbID, lookup: lookup, query: query, featureTitle: title.title)
        }
        return []
    }

    /// The usable titles of a query, in order: non-blank, case-insensitively unique, with a season phrase removed and
    /// at least one word left. At most `maximumTitles`.
    private static func titleSearches(for query: SubtitleProviderQuery) -> [TitleSearch] {
        var seen = Set<String>()
        var searches: [TitleSearch] = []
        for title in [query.title] + query.alternateTitles {
            guard searches.count < maximumTitles else { break }
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted else { continue }
            let (words, season) = StremioText.removingSeason(from: StremioText.words(of: trimmed))
            guard !words.isEmpty else { continue }
            searches.append(TitleSearch(title: title, normalizedTitle: words.joined(separator: " "), season: season ?? 1))
        }
        return searches
    }

    // MARK: - Episode lookup

    /// Kometa's season and offset apply only when Kometa gives a real season (1 or higher). When the offset table is
    /// unavailable, the search runs without an offset, and its rows are not trusted for automatic picking.
    private func episodeLookup(aniListID: Int, mapping: AnimeIDMapping, episode: Int) async -> StremioLookup {
        guard let offset = await offsets.offset(forAniListID: aniListID) else {
            return StremioLookup(season: mapping.season, episode: episode, trusted: false, isMovie: false)
        }
        guard let kometaSeason = offset.season, kometaSeason >= 1 else {
            return StremioLookup(season: mapping.season, episode: episode, trusted: true, isMovie: false)
        }
        return StremioLookup(season: kometaSeason, episode: episode + offset.episodeOffset, trusted: true, isMovie: false)
    }

    // MARK: - Requests

    private func searchRows(
        imdbID: String,
        lookup: StremioLookup,
        query: SubtitleProviderQuery,
        featureTitle: String?
    ) async throws -> [SubtitleCandidate] {
        let url = try Self.searchURL(imdbID: imdbID, lookup: lookup)
        let data = try await searchData(url)
        let response = try SubtitleProviderJSON.decode(StremioSearchResponse.self, from: data)
        return (response.subtitles ?? []).compactMap { row in
            Self.candidate(from: row, query: query, lookup: lookup, featureTitle: featureTitle)
        }
    }

    /// One immediate retry of the search request on a transient failure. Downloads are never retried.
    private func searchData(_ url: URL) async throws -> Data {
        do {
            return try await http.get(url, authorization: nil, accept: "application/json", limit: SubtitleProviderHTTP.searchResponseLimit)
        } catch let error where Self.isTransient(error) {
            return try await http.get(url, authorization: nil, accept: "application/json", limit: SubtitleProviderHTTP.searchResponseLimit)
        }
    }

    private static func isTransient(_ error: Error) -> Bool {
        switch error as? SubtitleProviderError {
        case let .httpStatus(status)?: (500..<600).contains(status)
        case .rateLimited?, .network?: true
        default: false
        }
    }

    private static func searchURL(imdbID: String, lookup: StremioLookup) throws -> URL {
        let path = lookup.isMovie
            ? "subtitles/movie/\(imdbID).json"
            : "subtitles/series/\(imdbID):\(lookup.season):\(lookup.episode).json"
        guard let url = URL(string: "https://\(apiHost)/\(path)") else { throw SubtitleProviderError.invalidRequest }
        return url
    }

    // MARK: - Candidates

    private static func candidate(
        from row: StremioSubtitleRow,
        query: SubtitleProviderQuery,
        lookup: StremioLookup,
        featureTitle: String?
    ) -> SubtitleCandidate? {
        guard let rowID = nonEmpty(row.id),
              let urlText = row.url,
              let url = URL(string: urlText),
              downloadHost(of: url) != nil,
              let language = subtitleLanguage(forCode: row.lang),
              query.languages.isEmpty || query.languages.contains(where: { $0.matches(language) }) else {
            return nil
        }
        let format = format(forFileName: row.subtitleFileName)
        guard format.isTextSubtitle else { return nil }
        var candidate = SubtitleCandidate(
            id: SubtitleCandidateID(provider: .openSubtitlesStremio, value: rowID),
            provider: .openSubtitlesStremio,
            displayName: nonEmpty(row.subtitleFileName) ?? nonEmpty(row.movieReleaseName) ?? "OpenSubtitles \(rowID)",
            language: language,
            languageEvidence: .provider,
            format: format,
            episode: episodeMatch(row, lookup: lookup),
            flags: [],
            downloadCount: nil,
            fetch: .url(url),
            providerScore: nil
        )
        candidate.featureTitle = featureTitle
        candidate.duplicateKey = "opensubtitles:\(rowID)"
        return candidate
    }

    private static func episodeMatch(_ row: StremioSubtitleRow, lookup: StremioLookup) -> EpisodeMatch {
        if lookup.isMovie { return .exact }
        guard lookup.trusted else { return .unknown }
        guard let rowSeason = row.season, let rowEpisode = row.episode else { return .unknown }
        return rowSeason == lookup.season && rowEpisode == lookup.episode ? .exact : .mismatch
    }

    private static func subtitleLanguage(forCode code: String?) -> SubtitleLanguage? {
        guard let code else { return nil }
        return languagesByCode[code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
    }

    /// The format from the file name's extension. A row without an extension, or without a file name, is an SRT.
    private static func format(forFileName fileName: String?) -> SubtitleFormat {
        guard let fileName, !fileName.isEmpty else { return .srt }
        let fileExtension = URL(fileURLWithPath: fileName).pathExtension
        return SubtitleFormat(fileExtension: fileExtension.isEmpty ? "srt" : fileExtension)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    /// The host of an https URL on `.strem.io`, or nil for any other URL.
    private static func downloadHost(of url: URL) -> String? {
        guard let host = SubtitleProviderHTTP.exactHost(of: url), host.hasSuffix(downloadHostSuffix) else { return nil }
        return host
    }
}

/// The season and episode number a search asks for, and whether rows may be trusted as exact matches.
private nonisolated struct StremioLookup: Sendable {
    let season: Int
    let episode: Int
    /// False when the offset table is unavailable: the rows then match as `.unknown`, never `.exact`.
    let trusted: Bool
    let isMovie: Bool
}

/// One usable title of a title-path query.
private nonisolated struct TitleSearch: Sendable {
    /// The query's own string. It becomes the candidates' feature title.
    let title: String
    /// The title's words without its season phrase, joined by single spaces.
    let normalizedTitle: String
    let season: Int
}

/// Text rules for title matching and IMDb ids. Words are lowercased, lose their diacritics, and keep only letters and
/// digits. Any other character separates words.
private nonisolated enum StremioText {
    static func words(of text: String) -> [String] {
        var words: [String] = []
        var current = ""
        for character in text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) {
            if character.isLetter || character.isNumber {
                current.append(character)
            } else if !current.isEmpty {
                words.append(current)
                current = ""
            }
        }
        if !current.isEmpty { words.append(current) }
        return words
    }

    /// The words without the first season phrase, and that season. The season is nil when the title has none.
    static func removingSeason(from words: [String]) -> (words: [String], season: Int?) {
        for index in words.indices {
            guard let phrase = seasonPhrase(in: words, at: index) else { continue }
            var rest = words
            rest.removeSubrange(index..<index + phrase.length)
            return (rest, phrase.season)
        }
        return (words, nil)
    }

    /// "Season N", "Nth Season", "S N" or "SN" starting at `index`. "Part N" is not a season phrase.
    private static func seasonPhrase(in words: [String], at index: Int) -> (length: Int, season: Int)? {
        let word = words[index]
        if index + 1 < words.count {
            let next = words[index + 1]
            if word == "season", let season = positive(next) { return (2, season) }
            if next == "season", let season = ordinal(word) { return (2, season) }
            if word == "s", let season = positive(next) { return (2, season) }
        }
        if word.hasPrefix("s"), let season = positive(String(word.dropFirst())) { return (1, season) }
        return nil
    }

    /// A number with an English ordinal suffix, such as "3rd".
    private static func ordinal(_ word: String) -> Int? {
        let suffixes = ["st", "nd", "rd", "th"]
        guard suffixes.contains(where: { word.hasSuffix($0) }) else { return nil }
        return positive(String(word.dropLast(2)))
    }

    private static func positive(_ digits: String) -> Int? {
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }), let value = Int(digits), value > 0 else {
            return nil
        }
        return value
    }

    /// `tt` followed by one or more ASCII digits.
    static func isIMDbID(_ value: String) -> Bool {
        let digits = value.dropFirst(2)
        return value.hasPrefix("tt") && !digits.isEmpty && digits.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// Whether `name` equals the normalized `title`, or starts with it followed by a word boundary.
    static func nameMatches(_ name: String, title: String) -> Bool {
        let normalizedName = words(of: name).joined(separator: " ")
        return normalizedName == title || normalizedName.hasPrefix(title + " ")
    }
}

/// The IMDb id and season that ARM maps one AniList entry to.
nonisolated struct AnimeIDMapping: Hashable, Sendable {
    let imdbID: String
    let season: Int
    /// ARM reports the entry as a movie.
    let isMovie: Bool
}

/// ARM lookups, memoized per AniList id for the actor's lifetime. Only successful mappings are kept. An unknown entry,
/// a missing IMDb id and a failed lookup are asked again next time.
actor AnimeIDMappingCache {
    static let endpoint = "https://arm.haglund.dev/api/v2/ids"

    private let http: SubtitleProviderHTTP
    private var mappings: [Int: AnimeIDMapping] = [:]

    init(http: SubtitleProviderHTTP) {
        self.http = http
    }

    /// Nil when ARM does not know the entry or has no valid IMDb id for it. Throws only when the lookup fails.
    func mapping(forAniListID aniListID: Int) async throws -> AnimeIDMapping? {
        if let cached = mappings[aniListID] { return cached }
        guard let url = URL(string: "\(Self.endpoint)?source=anilist&id=\(aniListID)") else {
            throw SubtitleProviderError.invalidRequest
        }
        let data: Data
        do {
            data = try await http.get(url, authorization: nil, accept: "application/json", limit: SubtitleProviderHTTP.searchResponseLimit)
        } catch SubtitleProviderError.notFound {
            return nil
        }
        guard let response = try SubtitleProviderJSON.decode(ARMIDsResponse?.self, from: data),
              let imdbID = response.imdb,
              StremioText.isIMDbID(imdbID) else {
            return nil
        }
        let season = response.thetvdbSeason.flatMap { $0 > 0 ? $0 : nil } ?? 1
        let mapping = AnimeIDMapping(imdbID: imdbID, season: season, isMovie: response.media?.lowercased() == "movie")
        mappings[aniListID] = mapping
        return mapping
    }
}

/// Cinemeta title searches, memoized per normalized title. Only a successful match is kept. A title without a match is
/// asked again next time.
actor CinemetaTitleCache {
    static let endpoint = "https://v3-cinemeta.strem.io/catalog/series/top/search="
    /// Only the first results count. A matching name further down the list is not trusted.
    static let matchWindow = 3

    private let http: SubtitleProviderHTTP
    private var imdbIDs: [String: String] = [:]

    init(http: SubtitleProviderHTTP) {
        self.http = http
    }

    /// The IMDb id of the first of the top results whose name matches `title`, or nil. `title` is normalized (see
    /// `StremioText.words(of:)`). Throws only when the lookup fails.
    func imdbID(forNormalizedTitle title: String) async throws -> String? {
        if let cached = imdbIDs[title] { return cached }
        let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        guard let encoded = title.addingPercentEncoding(withAllowedCharacters: unreserved),
              let url = URL(string: "\(Self.endpoint)\(encoded).json") else {
            throw SubtitleProviderError.invalidRequest
        }
        let data: Data
        do {
            data = try await http.get(url, authorization: nil, accept: "application/json", limit: SubtitleProviderHTTP.searchResponseLimit)
        } catch SubtitleProviderError.notFound {
            return nil
        }
        let response = try SubtitleProviderJSON.decode(CinemetaCatalogResponse.self, from: data)
        guard let imdbID = Self.imdbID(in: response.metas ?? [], matching: title) else { return nil }
        imdbIDs[title] = imdbID
        return imdbID
    }

    private static func imdbID(in metas: [CinemetaMeta], matching title: String) -> String? {
        for meta in metas.prefix(matchWindow) {
            guard let imdbID = [meta.id, meta.imdbID].compactMap({ $0 }).first(where: StremioText.isIMDbID),
                  let name = meta.name,
                  StremioText.nameMatches(name, title: title) else {
                continue
            }
            return imdbID
        }
        return nil
    }
}

private nonisolated struct StremioSearchResponse: Decodable, Sendable {
    let subtitles: [StremioSubtitleRow]?
}

private nonisolated struct StremioSubtitleRow: Decodable, Sendable {
    let id: String?
    let url: String?
    let lang: String?
    let subtitleFileName: String?
    let movieReleaseName: String?
    let season: Int?
    let episode: Int?
}

private nonisolated struct ARMIDsResponse: Decodable, Sendable {
    let imdb: String?
    let thetvdbSeason: Int?
    let media: String?

    private enum CodingKeys: String, CodingKey {
        case imdb
        case thetvdbSeason = "thetvdb-season"
        case media
    }
}

private nonisolated struct CinemetaCatalogResponse: Decodable, Sendable {
    let metas: [CinemetaMeta]?
}

private nonisolated struct CinemetaMeta: Decodable, Sendable {
    let id: String?
    let imdbID: String?
    let name: String?

    private enum CodingKeys: String, CodingKey {
        case id
        case imdbID = "imdb_id"
        case name
    }
}
