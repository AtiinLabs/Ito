import Foundation
import Testing
@testable import Ito

struct TranslationProgressTests {
    private let sample = Data(#"{"version":1,"sourceLanguage":"en","total":1710,"languages":{"zh-Hans":{"translated":918},"id":{"translated":3}}}"#.utf8)

    @Test func progressDecodesAndEnglishIsImplicitlyComplete() throws {
        let progress = try #require(TranslationProgress.decode(sample))
        #expect(progress.share(for: "en") == TranslationShare(translated: 1710, total: 1710))
        #expect(progress.share(for: "zh-Hans") == TranslationShare(translated: 918, total: 1710))
        #expect(progress.share(for: "id") == TranslationShare(translated: 3, total: 1710))
        #expect(progress.share(for: "fr") == nil)
    }

    @Test(arguments: ["garbage", "{}", "[]", #"{"sourceLanguage":"en","total":0}"#, #"{"sourceLanguage":"en","total":-1}"#])
    func unreadableOrUnusableProgressIsAbsent(json: String) {
        #expect(TranslationProgress.decode(Data(json.utf8)) == nil)
    }

    @Test func aBundleWithNoProgressFileHasNoShares() throws {
        let directory = try temporaryBundleDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundle = try #require(Bundle(path: directory.path))
        #expect(BundleTranslationProgressSource(bundle: bundle).load() == nil)
    }

    @Test func aBundleReadsTheBuildProducedResourceAndIgnoresGarbage() throws {
        let directory = try temporaryBundleDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let resource = directory.appendingPathComponent("TranslationProgress.json")
        try sample.write(to: resource)
        let bundle = try #require(Bundle(path: directory.path))
        #expect(BundleTranslationProgressSource(bundle: bundle).load()?.total == 1710)
        try Data("garbage".utf8).write(to: resource)
        #expect(BundleTranslationProgressSource(bundle: bundle).load() == nil)
    }

    @Test func shareBoundariesUseTheActualFraction() {
        let zero = TranslationShare(translated: 0, total: 1710)
        #expect(zero.fraction == 0)
        #expect(!zero.isComplete)
        #expect(!zero.isUnderOnePercent)
        #expect(TranslationShare(translated: 1, total: 1710).isUnderOnePercent)
        // 17 / 1710 is still 0.994%, even though rounding it for display would show 1%.
        #expect(TranslationShare(translated: 17, total: 1710).isUnderOnePercent)
        #expect(!TranslationShare(translated: 18, total: 1710).isUnderOnePercent)
        #expect(!TranslationShare(translated: 1, total: 100).isUnderOnePercent)
        #expect(TranslationShare(translated: 1710, total: 1710).isComplete)
        #expect(TranslationShare(translated: 1711, total: 1710).fraction == 1)
        #expect(!TranslationShare(translated: 0, total: 0).isComplete)
    }

    private func temporaryBundleDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranslationProgressTests-\(UUID().uuidString).bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}
