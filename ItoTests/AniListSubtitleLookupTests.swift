import Foundation
import Testing
@testable import Ito

struct AniListSubtitleLookupTests {
    @Test func graphQLErrorsPayloadThrowsInsteadOfReportingNoMatch() async {
        let lookup = Self.lookup(status: 200, body: #"{"errors":[{"message":"Too Many Requests."}],"data":{"Media":null}}"#)
        await #expect(throws: AniListSubtitleLookupError.graphQLError) {
            _ = try await lookup.aniListID(forMALID: 5114)
        }
    }

    @Test func mediaPayloadReturnsItsAniListID() async throws {
        let lookup = Self.lookup(status: 200, body: #"{"data":{"Media":{"id":1535}}}"#)
        let id = try await lookup.aniListID(forMALID: 5114)
        #expect(id == 1535)
    }

    @Test func successfulEmptyMediaIsANoMatch() async throws {
        let lookup = Self.lookup(status: 200, body: #"{"data":{"Media":null}}"#)
        let id = try await lookup.aniListID(forMALID: 999_999)
        #expect(id == nil)
    }

    @Test func notFoundStatusIsANoMatch() async throws {
        let lookup = Self.lookup(status: 404, body: "")
        let id = try await lookup.aniListID(forMALID: 1)
        #expect(id == nil)
    }

    @Test func serverErrorStatusThrowsInsteadOfReportingNoMatch() async {
        let lookup = Self.lookup(status: 503, body: "")
        await #expect(throws: AniListSubtitleLookupError.unexpectedStatus(503)) {
            _ = try await lookup.aniListID(forMALID: 1)
        }
    }

    @Test func transportFailureThrowsTransportError() async {
        let lookup = AniListSubtitleLookup(requestData: { _ in throw URLError(.notConnectedToInternet) })
        await #expect(throws: AniListSubtitleLookupError.transport) {
            _ = try await lookup.aniListID(forMALID: 1)
        }
    }

    @Test func undecodableBodyThrowsMalformedResponse() async {
        let lookup = Self.lookup(status: 200, body: "<html>")
        await #expect(throws: AniListSubtitleLookupError.malformedResponse) {
            _ = try await lookup.aniListID(forMALID: 1)
        }
    }

    @Test func mediaWithANonIntegerIDIsMalformedNotNoMatch() async {
        let lookup = Self.lookup(status: 200, body: #"{"data":{"Media":{"id":"abc"}}}"#)
        await #expect(throws: AniListSubtitleLookupError.malformedResponse) {
            _ = try await lookup.aniListID(forMALID: 1)
        }
    }

    private static func lookup(status: Int, body: String) -> AniListSubtitleLookup {
        AniListSubtitleLookup { _ in
            guard let response = HTTPURLResponse(
                url: AniListSubtitleLookup.endpoint,
                statusCode: status,
                httpVersion: nil,
                headerFields: nil
            ) else {
                throw URLError(.badServerResponse)
            }
            return (Data(body.utf8), response)
        }
    }
}
