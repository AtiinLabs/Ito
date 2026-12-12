import Foundation

nonisolated struct AniSkipMALResolver: Sendable {
    private static let endpoint = URL(string: "https://graphql.anilist.co")!
    private let requestData: @Sendable (URLRequest) async throws -> (Data, URLResponse)

    init(authority: @escaping @Sendable () -> NetworkRequestAuthority) {
        let session = URLSession(configuration: .ephemeral)
        self.init { request in
            let authority = authority()
            // The HTTP transport treats POST as potentially mutating; enforce read cancellation
            // and late-result rejection for this query without changing redirect handling.
            return try await authority.perform {
                try await PolicyHTTPTransport(session: session, authority: authority).data(for: request)
            }
        }
    }

    init(requestData: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) {
        self.requestData = requestData
    }

    func resolve(title: String) async throws -> Int? {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = Self.normalize(title)
        guard !normalized.isEmpty else { return nil }

        var request = URLRequest(url: Self.endpoint, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(Query(variables: ["title": title]))
        let (data, response) = try await requestData(request)
        guard let response = response as? HTTPURLResponse, response.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        guard envelope.errors?.isEmpty != false, let page = envelope.data?.page else {
            throw URLError(.cannotParseResponse)
        }
        guard !page.pageInfo.hasNextPage else { return nil }

        var match: Int?
        for media in page.media where media.title.matches(normalized) {
            guard match == nil, let id = media.idMal, id > 0 else { return nil }
            match = id
        }
        return match
    }

    // Keep punctuation and season markers. Search rank alone is not identity evidence.
    private static func normalize(_ title: String) -> String {
        title.precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US"))
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    private struct Query: Encodable {
        let query = """
            query ($title: String!) {
              Page(page: 1, perPage: 50) {
                pageInfo { hasNextPage }
                media(search: $title, type: ANIME, sort: SEARCH_MATCH) {
                  idMal
                  title { english romaji native }
                }
              }
            }
            """
        let variables: [String: String]
    }

    private struct Envelope: Decodable {
        struct Failure: Decodable { let message: String }
        struct Result: Decodable {
            let page: Page
            private enum CodingKeys: String, CodingKey { case page = "Page" }
        }
        let data: Result?
        let errors: [Failure]?
    }

    private struct Page: Decodable {
        struct PageInfo: Decodable { let hasNextPage: Bool }
        struct Media: Decodable {
            struct Title: Decodable {
                let english: String?
                let romaji: String?
                let native: String?

                func matches(_ normalized: String) -> Bool {
                    matches(english, normalized) || matches(romaji, normalized) || matches(native, normalized)
                }

                private func matches(_ title: String?, _ normalized: String) -> Bool {
                    guard let title else { return false }
                    return AniSkipMALResolver.normalize(title) == normalized
                }
            }
            let idMal: Int?
            let title: Title
        }
        let pageInfo: PageInfo
        let media: [Media]
    }
}
