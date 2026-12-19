import Foundation
import Testing
@testable import Ito

/// `summary` is optional descriptive text an index may publish; whatever it holds, it never costs the index.
struct RepoPackageSummaryTests {
    private func decode(_ summaryField: String) throws -> RepoPackage {
        let json = """
            {
              \(summaryField)
              "id": "plugin.example", "name": "Example", "version": "1.0.0", "min_app_version": "1.0.0",
              "download_url": "example.ito", "sha256": "abc", "type": "manga"
            }
            """
        return try JSONDecoder().decode(RepoPackage.self, from: Data(json.utf8))
    }

    @Test func aPublishedSummaryIsKeptVerbatim() throws {
        #expect(try decode(#""summary": "Read from your Kavita server","#).summary == "Read from your Kavita server")
    }

    @Test func aSummaryIsTrimmedButNeverRewritten() throws {
        #expect(try decode(#""summary": "  Self-hosted\nlibrary  ","#).summary == "Self-hosted\nlibrary")
    }

    @Test(arguments: [
        "",
        #""summary": "","#,
        #""summary": "   \n ","#,
        #""summary": null,"#
    ])
    func missingEmptyAndWhitespaceOnlySummariesAreNil(field: String) throws {
        #expect(try decode(field).summary == nil)
    }

    @Test(arguments: [
        #""summary": 42,"#,
        #""summary": ["a", "b"],"#,
        #""summary": {"en": "Hello"},"#,
        #""summary": true,"#
    ])
    func aSummaryOfAnotherTypeIsNilAndTheRestOfThePackageStillDecodes(field: String) throws {
        let package = try decode(field)
        #expect(package.summary == nil)
        #expect(package.id == "plugin.example")
        #expect(package.name == "Example")
    }

    @Test func aBadSummaryDoesNotMakeTheWholeIndexUndecodable() throws {
        let json = """
            {
              "repo_name": "Repo", "repo_url": "https://example.com", "description": "",
              "packages": [
                { "summary": 7, "id": "a", "name": "A", "version": "1", "min_app_version": "1",
                  "download_url": "a.ito", "sha256": "x", "type": "manga" },
                { "summary": "Fine", "id": "b", "name": "B", "version": "1", "min_app_version": "1",
                  "download_url": "b.ito", "sha256": "y", "type": "anime" }
              ]
            }
            """
        let index = try JSONDecoder().decode(RepoIndex.self, from: Data(json.utf8))
        #expect(index.packages.map(\.summary) == [nil, "Fine"])
    }

    @Test func aStoredIndexKeepsItsSummariesThroughARoundTrip() throws {
        let package = RepoPackage(
            id: "plugin.example", name: "Example", version: "1.0.0", minAppVersion: "1.0.0",
            downloadUrl: "example.ito", iconUrl: nil, sha256: "abc", pluginType: "manga",
            archived: nil, archivedReason: nil, archivedDate: nil,
            summary: "Read from your own server"
        )
        let index = RepoIndex(repoName: "Repo", repoUrl: "https://example.com", description: "", packages: [package])

        let decoded = try JSONDecoder().decode(RepoIndex.self, from: JSONEncoder().encode(index))

        #expect(decoded == index)
        #expect(decoded.packages.first?.summary == "Read from your own server")
    }

    @Test func theMemberwiseInitNormalizesLikeTheDecoder() {
        let package = RepoPackage(
            id: "a", name: "A", version: "1", minAppVersion: "1", downloadUrl: "a.ito", iconUrl: nil,
            sha256: "x", pluginType: "manga", archived: nil, archivedReason: nil, archivedDate: nil,
            summary: "   "
        )
        #expect(package.summary == nil)
    }
}
