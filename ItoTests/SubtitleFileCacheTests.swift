import Foundation
import Testing
@testable import Ito

@Suite(.serialized)
struct SubtitleFileCacheTests {
    private static let episode = SubtitleCacheKey(pluginId: "plugin.subs", canonicalMediaId: "show-1", episodeKey: "s1e1")
    private static let otherEpisode = SubtitleCacheKey(pluginId: "plugin.subs", canonicalMediaId: "show-1", episodeKey: "s1e2")
    private static let touchTime = Date(timeIntervalSince1970: 1_000_100)
    private static let oldTime = Date(timeIntervalSince1970: 1_000_000)

    @Test func savedEpisodeFilesReadBackOnlyForTheirOwnEpisode() async throws {
        let root = Self.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = SubtitleFileCache(rootDirectory: root)
        let payload = Data("first subtitle".utf8)

        try await cache.write(payload, fileName: "a.srt", for: Self.episode)

        let own = try await cache.read(fileName: "a.srt", for: Self.episode)
        let other = try await cache.read(fileName: "a.srt", for: Self.otherEpisode)
        let missing = try await cache.read(fileName: "b.srt", for: Self.episode)
        #expect(own == payload)
        #expect(other == nil)
        #expect(missing == nil)
    }

    @Test func rewritingAFileReplacesItsContents() async throws {
        let root = Self.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = SubtitleFileCache(rootDirectory: root)

        try await cache.write(Data("old".utf8), fileName: "a.srt", for: Self.episode)
        try await cache.write(Data("new contents".utf8), fileName: "a.srt", for: Self.episode)

        let stored = try await cache.read(fileName: "a.srt", for: Self.episode)
        #expect(stored == Data("new contents".utf8))
    }

    @Test func manifestRoundTripsForItsEpisodeOnly() async throws {
        let root = Self.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = SubtitleFileCache(rootDirectory: root)
        let manifest = Data(#"{"files":["a.srt"]}"#.utf8)

        try await cache.writeManifest(manifest, for: Self.episode)

        let stored = try await cache.readManifest(for: Self.episode)
        let other = try await cache.readManifest(for: Self.otherEpisode)
        #expect(stored == manifest)
        #expect(other == nil)
    }

    @Test func totalBytesCountsEveryCachedFileAcrossEpisodesAndArchives() async throws {
        let root = Self.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = SubtitleFileCache(rootDirectory: root)

        try await cache.write(Data(repeating: 1, count: 3), fileName: "a.srt", for: Self.episode)
        try await cache.write(Data(repeating: 2, count: 5), fileName: "b.srt", for: Self.otherEpisode)
        try await cache.writeArchive(Data(repeating: 3, count: 7), fileName: "pack.zip")

        let total = try await cache.totalBytes()
        #expect(total == 15)
    }

    @Test func clearRemovesEverythingAndLaterReadsMiss() async throws {
        let root = Self.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = SubtitleFileCache(rootDirectory: root)

        try await cache.clear()
        try await cache.write(Data("payload".utf8), fileName: "a.srt", for: Self.episode)
        try await cache.clear()

        let stored = try await cache.read(fileName: "a.srt", for: Self.episode)
        let total = try await cache.totalBytes()
        #expect(stored == nil)
        #expect(total == 0)
    }

    @Test func writesOverTheByteCapEvictTheLeastRecentlyUsedFileFirst() async throws {
        let root = Self.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = SubtitleFileCache(rootDirectory: root, byteCap: 100, now: { Self.touchTime })

        try await cache.write(Data(repeating: 0xA, count: 60), fileName: "a.srt", for: Self.episode)
        try await cache.write(Data(repeating: 0xB, count: 30), fileName: "b.srt", for: Self.episode)
        try Self.setModified(Self.oldTime, at: Self.fileURL(root: root, key: Self.episode, fileName: "a.srt"))
        try Self.setModified(Self.oldTime.addingTimeInterval(1), at: Self.fileURL(root: root, key: Self.episode, fileName: "b.srt"))

        // Reading `a.srt` marks it as used, so `b.srt` is now the least recently used file.
        let touched = try await cache.read(fileName: "a.srt", for: Self.episode)
        #expect(touched == Data(repeating: 0xA, count: 60))

        try await cache.write(Data(repeating: 0xC, count: 30), fileName: "c.srt", for: Self.episode)

        let evicted = try await cache.read(fileName: "b.srt", for: Self.episode)
        let kept = try await cache.read(fileName: "a.srt", for: Self.episode)
        let newest = try await cache.read(fileName: "c.srt", for: Self.episode)
        let total = try await cache.totalBytes()
        #expect(evicted == nil)
        #expect(kept == Data(repeating: 0xA, count: 60))
        #expect(newest == Data(repeating: 0xC, count: 30))
        #expect(total == 90)
    }

    @Test func defaultByteCapIsOneHundredMebibytes() {
        #expect(SubtitleFileCache.defaultByteCap == 100 * 1024 * 1024)
    }

    @Test func writeThatFillsTheCapExactlyKeepsEverythingAndTheNextByteEvictsTheOldestFile() async throws {
        let root = Self.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = SubtitleFileCache(rootDirectory: root, byteCap: 10, now: { Self.touchTime })

        try await cache.write(Data(repeating: 0x1, count: 6), fileName: "old.srt", for: Self.episode)
        try Self.setModified(Self.oldTime, at: Self.fileURL(root: root, key: Self.episode, fileName: "old.srt"))
        try await cache.write(Data(repeating: 0x2, count: 4), fileName: "new.srt", for: Self.otherEpisode)
        let exactTotal = try await cache.totalBytes()
        #expect(exactTotal == 10)

        try await cache.write(Data([0x3]), fileName: "extra.srt", for: Self.otherEpisode)

        let evicted = try await cache.read(fileName: "old.srt", for: Self.episode)
        let kept = try await cache.read(fileName: "new.srt", for: Self.otherEpisode)
        let extra = try await cache.read(fileName: "extra.srt", for: Self.otherEpisode)
        let total = try await cache.totalBytes()
        #expect(evicted == nil)
        #expect(kept == Data(repeating: 0x2, count: 4))
        #expect(extra == Data([0x3]))
        #expect(total == 5)
    }

    @Test func archivesOlderThanTwentyFourHoursArePrunedWhenANewArchiveIsWritten() async throws {
        let root = Self.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let reference = Date()
        let cache = SubtitleFileCache(rootDirectory: root, now: { reference })

        try await cache.writeArchive(Data("old".utf8), fileName: "old.zip")
        try await cache.writeArchive(Data("fresh".utf8), fileName: "fresh.zip")
        try Self.setModified(
            reference.addingTimeInterval(-25 * 60 * 60),
            at: Self.archiveURL(root: root, fileName: "old.zip")
        )
        try Self.setModified(
            reference.addingTimeInterval(-60 * 60),
            at: Self.archiveURL(root: root, fileName: "fresh.zip")
        )

        try await cache.writeArchive(Data("new".utf8), fileName: "new.zip")

        let old = try await cache.readArchive(fileName: "old.zip")
        let fresh = try await cache.readArchive(fileName: "fresh.zip")
        let new = try await cache.readArchive(fileName: "new.zip")
        #expect(old == nil)
        #expect(fresh == Data("fresh".utf8))
        #expect(new == Data("new".utf8))
    }

    @Test func fileNamesThatCouldEscapeTheirFolderAreRejectedBeforeAnyWrite() async throws {
        let root = Self.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = SubtitleFileCache(rootDirectory: root)
        let hostileNames = ["", ".", "..", "../escape.srt", "nested/a.srt", "nested\\a.srt", ".hidden.srt"]

        for name in hostileNames {
            await #expect(throws: SubtitleFileCacheError.invalidFileName) {
                try await cache.write(Data("x".utf8), fileName: name, for: Self.episode)
            }
        }

        let total = try await cache.totalBytes()
        #expect(total == 0)
    }

    @Test func episodeFolderNameHidesTheTitleAndSeparatesEpisodes() {
        let titled = SubtitleCacheKey(pluginId: "plugin.subs", canonicalMediaId: "Secret Show Title", episodeKey: "s1e1")
        let nextEpisode = SubtitleCacheKey(pluginId: "plugin.subs", canonicalMediaId: "Secret Show Title", episodeKey: "s1e2")

        let name = titled.directoryName
        #expect(name.count == 64)
        #expect(name.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        #expect(!name.contains("Secret"))
        #expect(name != nextEpisode.directoryName)
        #expect(name == titled.directoryName)
    }

    // MARK: - Helpers

    private static func makeRoot() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private static func fileURL(root: URL, key: SubtitleCacheKey, fileName: String) -> URL {
        root.appendingPathComponent(key.directoryName, isDirectory: true).appendingPathComponent(fileName)
    }

    private static func archiveURL(root: URL, fileName: String) -> URL {
        root.appendingPathComponent("archives", isDirectory: true).appendingPathComponent(fileName)
    }

    private static func setModified(_ date: Date, at url: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }
}
