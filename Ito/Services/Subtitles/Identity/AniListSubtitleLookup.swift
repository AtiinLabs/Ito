import Foundation

/// Failures from the AniList lookup. Carries no response bodies, URLs, or identifiers.
nonisolated enum AniListSubtitleLookupError: Error, Equatable, Sendable {
    case transport
    case unexpectedStatus(Int)
    case malformedResponse
    case graphQLError
}

/// One AniList anime returned by a title search. Titles and the cover URL are display text only and are never logged.
nonisolated struct AniListSeriesCandidate: Equatable, Sendable {
    let aniListID: Int
    /// Preferred display title: English when AniList has one, otherwise romaji.
    let title: String
    let romajiTitle: String?
    let englishTitle: String?
    let year: Int?
    let format: AnimeFormat?
    let episodeCount: Int?
    let coverURL: URL?
}

/// Resolves a MyAnimeList id to an AniList id with one exact GraphQL lookup. No authentication is needed.
nonisolated struct AniListSubtitleLookup: Sendable {
    static let endpoint = URL(string: "https://graphql.anilist.co")!

    static let malToAniListQuery = """
        query ($idMal: Int) {
          Media(idMal: $idMal, type: ANIME) {
            id
          }
        }
        """

    static let titleSearchQuery = """
        query ($search: String) {
          Page(perPage: 10) {
            media(search: $search, type: ANIME) {
              id
              title {
                english
                romaji
              }
              seasonYear
              format
              episodes
              coverImage {
                medium
              }
            }
          }
        }
        """

    private let requestData: @Sendable (URLRequest) async throws -> (Data, URLResponse)

    init(requestData: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) {
        self.requestData = requestData
    }

    /// Returns the AniList id for a MAL id, or nil when AniList has no anime with that MAL id.
    func aniListID(forMALID malID: Int) async throws -> Int? {
        guard let data = try await send(query: Self.malToAniListQuery, variables: ["idMal": malID]) else {
            return nil
        }
        return try Self.parseMediaID(data)
    }

    /// Searches AniList anime by title. Returns at most ten candidates; an empty array is no match.
    func searchSeries(title: String) async throws -> [AniListSeriesCandidate] {
        guard let data = try await send(query: Self.titleSearchQuery, variables: ["search": title]) else {
            return []
        }
        return try Self.parseSearchResults(data)
    }

    /// Returns the response body, or nil for a 404. Transport and other status failures throw.
    private func send(query: String, variables: [String: Any]) async throws -> Data? {
        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "query": query,
            "variables": variables
        ])

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await requestData(request)
        } catch {
            throw AniListSubtitleLookupError.transport
        }
        guard let http = response as? HTTPURLResponse else {
            throw AniListSubtitleLookupError.malformedResponse
        }
        if http.statusCode == 404 {
            return nil
        }
        guard (200..<300).contains(http.statusCode) else {
            throw AniListSubtitleLookupError.unexpectedStatus(http.statusCode)
        }
        return data
    }

    static func parseMediaID(_ data: Data) throws -> Int? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AniListSubtitleLookupError.malformedResponse
        }
        if root["errors"] != nil {
            // A GraphQL errors payload is a failed lookup, not "no match": only a successful empty Media is no match.
            throw AniListSubtitleLookupError.graphQLError
        }
        guard let dataObject = root["data"] as? [String: Any] else {
            throw AniListSubtitleLookupError.malformedResponse
        }
        guard let media = dataObject["Media"] as? [String: Any] else {
            return nil
        }
        guard let id = media["id"] as? Int else {
            throw AniListSubtitleLookupError.malformedResponse
        }
        return id
    }

    static func parseSearchResults(_ data: Data) throws -> [AniListSeriesCandidate] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AniListSubtitleLookupError.malformedResponse
        }
        if root["errors"] != nil {
            throw AniListSubtitleLookupError.graphQLError
        }
        guard let dataObject = root["data"] as? [String: Any],
              let page = dataObject["Page"] as? [String: Any],
              let media = page["media"] as? [[String: Any]]
        else {
            throw AniListSubtitleLookupError.malformedResponse
        }
        return try media.map { entry in
            guard let id = entry["id"] as? Int, let titles = entry["title"] as? [String: Any] else {
                throw AniListSubtitleLookupError.malformedResponse
            }
            let romaji = titles["romaji"] as? String
            let english = titles["english"] as? String
            let cover = (entry["coverImage"] as? [String: Any])?["medium"] as? String
            return AniListSeriesCandidate(
                aniListID: id,
                title: english ?? romaji ?? "",
                romajiTitle: romaji,
                englishTitle: english,
                year: entry["seasonYear"] as? Int,
                format: (entry["format"] as? String).flatMap { AnimeFormat(rawValue: $0) },
                episodeCount: entry["episodes"] as? Int,
                coverURL: cover.flatMap { URL(string: $0) }
            )
        }
    }
}
