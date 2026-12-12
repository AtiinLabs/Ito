import Foundation
import Testing
@testable import Ito

struct AniSkipMALResolverTests {
    @Test
    func sendsPublicTitleVariableAndResolvesNormalizedExactMatch() async throws {
        let capture = AniSkipMALRequestCapture()
        let resolver = try resolver(
            media: [
                media(16498, english: "Attack on Titan", romaji: "Shingeki no Kyojin", native: "進撃の巨人"),
                media(25777, english: "Attack on Titan Season 2", romaji: "Shingeki no Kyojin Season 2")
            ],
            capture: capture
        )

        let inputTitle = "Attáck   ON Titan"
        let malID = try await resolver.resolve(title: inputTitle)

        #expect(malID == 16498)
        let request = try #require(capture.request)
        #expect(request.url?.scheme == "https")
        #expect(request.url?.host == "graphql.anilist.co")
        #expect(request.httpMethod == "POST")
        #expect(request.httpShouldHandleCookies == false)
        #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")

        let bodyData = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        let query = try #require(body["query"] as? String)
        let variables = try #require(body["variables"] as? [String: Any])
        #expect(query.contains("$title"))
        #expect(!query.contains(inputTitle))
        #expect(variables["title"] as? String == inputTitle)
        #expect(variables.count == 1)
    }

    @Test
    func multipleExactTitleRecordsAreRejectedEvenWithTheSameMALID() async throws {
        let resolver = try resolver(
            media: [
                media(16498, english: "Attack on Titan"),
                media(16498, romaji: "Attack on Titan")
            ]
        )

        #expect(try await resolver.resolve(title: "Attack on Titan") == nil)
    }

    @Test
    func conflictingOrMissingMALIDsForExactTitlesAreRejected() async throws {
        let conflictingIDs = try resolver(
            media: [
                media(16498, english: "Attack on Titan"),
                media(99999, romaji: "Attack on Titan")
            ]
        )
        let missingID = try resolver(media: [media(nil, native: "Attack on Titan")])

        #expect(try await conflictingIDs.resolve(title: "Attack on Titan") == nil)
        #expect(try await missingID.resolve(title: "Attack on Titan") == nil)
    }

    @Test
    func missingDataAndGraphQLErrorsThrowWhileNoMatchReturnsNil() async throws {
        let incompleteResponse = AniSkipMALResolver { _ in
            (Data("{}".utf8), Self.httpResponse())
        }
        let graphQLError = AniSkipMALResolver { _ in
            (Data("{\"errors\":[{\"message\":\"Unavailable\"}]}".utf8), Self.httpResponse())
        }
        let noMatch = try resolver(media: [media(25777, english: "Attack on Titan Season 2")])

        await #expect(throws: (any Error).self) {
            try await incompleteResponse.resolve(title: "Attack on Titan")
        }
        await #expect(throws: (any Error).self) {
            try await graphQLError.resolve(title: "Attack on Titan")
        }
        #expect(try await noMatch.resolve(title: "Attack on Titan") == nil)
    }

    @Test
    func incompleteSearchPageIsRejectedEvenWhenItContainsAnExactMatch() async throws {
        let resolver = try resolver(
            media: [media(16498, english: "Attack on Titan")],
            hasNextPage: true
        )

        #expect(try await resolver.resolve(title: "Attack on Titan") == nil)
    }

    @Test
    func nonPositiveMALIDIsRejected() async throws {
        let resolver = try resolver(media: [media(0, english: "Attack on Titan")])

        #expect(try await resolver.resolve(title: "Attack on Titan") == nil)
    }

    private func resolver(
        media: [[String: Any]],
        hasNextPage: Bool = false,
        capture: AniSkipMALRequestCapture? = nil
    ) throws -> AniSkipMALResolver {
        let response = try Self.response(media: media, hasNextPage: hasNextPage)
        return AniSkipMALResolver { request in
            capture?.store(request)
            return (Data(response.utf8), Self.httpResponse())
        }
    }

    private func media(
        _ malID: Int?,
        english: String? = nil,
        romaji: String? = nil,
        native: String? = nil
    ) -> [String: Any] {
        [
            "idMal": malID.map { $0 as Any } ?? NSNull(),
            "title": [
                "english": english as Any? ?? NSNull(),
                "romaji": romaji as Any? ?? NSNull(),
                "native": native as Any? ?? NSNull()
            ]
        ]
    }

    private static func response(media: [[String: Any]], hasNextPage: Bool) throws -> String {
        let object: [String: Any] = [
            "data": [
                "Page": [
                    "pageInfo": ["hasNextPage": hasNextPage],
                    "media": media
                ]
            ]
        ]
        return try #require(String(data: JSONSerialization.data(withJSONObject: object), encoding: .utf8))
    }

    private static func httpResponse() -> HTTPURLResponse {
        HTTPURLResponse(
            url: URL(string: "https://graphql.anilist.co")!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
    }
}

private final class AniSkipMALRequestCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var storedRequest: URLRequest?

    var request: URLRequest? {
        lock.withLock { storedRequest }
    }

    func store(_ request: URLRequest) {
        lock.withLock { storedRequest = request }
    }
}
