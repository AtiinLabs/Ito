import CryptoKit
import Foundation

/// Identifies one episode's found-subtitle folder. Only its hash reaches the file system.
nonisolated struct SubtitleCacheKey: Hashable, Sendable {
    let pluginId: String
    let canonicalMediaId: String
    let episodeKey: String

    /// Hex of SHA-256 over `pluginId|canonicalMediaId|episodeKey`, so no title or id appears in a path.
    var directoryName: String {
        let digest = SHA256.hash(data: Data("\(pluginId)|\(canonicalMediaId)|\(episodeKey)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// Failures from the file cache. Carries no paths, file names, or payloads.
nonisolated enum SubtitleFileCacheError: Error, Equatable, Sendable {
    case invalidFileName
    case io
}

/// On-disk cache of processed found subtitles, under `Library/Caches/Subtitles/v1`.
///
/// Layout:
/// - `<episode hash>/` holds processed subtitle files and a `manifest.json` blob. The blob is opaque here.
/// - `archives/` holds downloaded archives, pruned after 24 hours so other episodes can reuse them.
///
/// The whole folder is capped at `byteCap` with least-recently-used eviction, checked after every write.
/// `Caches` may be purged by iOS at any time. A miss is therefore normal and never an error.
actor SubtitleFileCache {
    static let defaultByteCap = 100 * 1024 * 1024
    static let archiveRetention: TimeInterval = 24 * 60 * 60
    static let manifestFileName = "manifest.json"

    private let rootDirectory: URL
    private let byteCap: Int
    private let now: @Sendable () -> Date

    init(
        rootDirectory: URL,
        byteCap: Int = SubtitleFileCache.defaultByteCap,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.rootDirectory = rootDirectory
        self.byteCap = byteCap
        self.now = now
    }

    /// `Library/Caches/Subtitles/v1` in the app's caches directory.
    static func defaultRootDirectory() throws -> URL {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            throw SubtitleFileCacheError.io
        }
        return caches
            .appendingPathComponent("Subtitles", isDirectory: true)
            .appendingPathComponent("v1", isDirectory: true)
    }

    // MARK: - Episode files

    func write(_ data: Data, fileName: String, for key: SubtitleCacheKey) throws {
        let directory = episodeDirectory(for: key)
        let url = directory.appendingPathComponent(try Self.validated(fileName))
        try Self.createDirectory(directory)
        try Self.write(data, to: url)
        try enforceByteCap()
    }

    func read(fileName: String, for key: SubtitleCacheKey) throws -> Data? {
        try readTouching(episodeDirectory(for: key).appendingPathComponent(try Self.validated(fileName)))
    }

    func writeManifest(_ data: Data, for key: SubtitleCacheKey) throws {
        try write(data, fileName: Self.manifestFileName, for: key)
    }

    func readManifest(for key: SubtitleCacheKey) throws -> Data? {
        try read(fileName: Self.manifestFileName, for: key)
    }

    // MARK: - Archives

    func writeArchive(_ data: Data, fileName: String) throws {
        try pruneArchives()
        let directory = archivesDirectory
        let url = directory.appendingPathComponent(try Self.validated(fileName))
        try Self.createDirectory(directory)
        try Self.write(data, to: url)
        try enforceByteCap()
    }

    func readArchive(fileName: String) throws -> Data? {
        try readTouching(archivesDirectory.appendingPathComponent(try Self.validated(fileName)))
    }

    // MARK: - Maintenance

    /// Total bytes of every cached file, for the Storage settings row.
    func totalBytes() throws -> Int {
        try cachedFiles().reduce(0) { $0 + $1.size }
    }

    /// Removes the whole cache. Used by the "Clear" action; a later read simply misses.
    func clear() throws {
        guard FileManager.default.fileExists(atPath: rootDirectory.path) else {
            return
        }
        do {
            try FileManager.default.removeItem(at: rootDirectory)
        } catch {
            throw SubtitleFileCacheError.io
        }
    }

    // MARK: - Private

    private var archivesDirectory: URL {
        rootDirectory.appendingPathComponent("archives", isDirectory: true)
    }

    private func episodeDirectory(for key: SubtitleCacheKey) -> URL {
        rootDirectory.appendingPathComponent(key.directoryName, isDirectory: true)
    }

    /// Rejects names that could escape their folder. Only a bare file name is allowed.
    private static func validated(_ fileName: String) throws -> String {
        guard !fileName.isEmpty,
              fileName != ".",
              fileName != "..",
              !fileName.contains("/"),
              !fileName.contains("\\"),
              !fileName.hasPrefix(".")
        else {
            throw SubtitleFileCacheError.invalidFileName
        }
        return fileName
    }

    private static func createDirectory(_ directory: URL) throws {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw SubtitleFileCacheError.io
        }
    }

    private static func write(_ data: Data, to url: URL) throws {
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw SubtitleFileCacheError.io
        }
    }

    /// Reads a file and marks it as recently used, so LRU eviction keeps what the user touches.
    private func readTouching(_ url: URL) throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        do {
            let data = try Data(contentsOf: url)
            try? FileManager.default.setAttributes([.modificationDate: now()], ofItemAtPath: url.path)
            return data
        } catch {
            throw SubtitleFileCacheError.io
        }
    }

    private func pruneArchives() throws {
        let cutoff = now().addingTimeInterval(-Self.archiveRetention)
        for file in try cachedFiles() where file.url.path.hasPrefix(archivesDirectory.path + "/") {
            if file.modified < cutoff {
                try? FileManager.default.removeItem(at: file.url)
            }
        }
    }

    private func enforceByteCap() throws {
        var files = try cachedFiles()
        var total = files.reduce(0) { $0 + $1.size }
        guard total > byteCap else {
            return
        }
        files.sort { $0.modified < $1.modified }
        for file in files where total > byteCap {
            do {
                try FileManager.default.removeItem(at: file.url)
            } catch {
                throw SubtitleFileCacheError.io
            }
            total -= file.size
        }
    }

    private struct CachedFile {
        let url: URL
        let size: Int
        let modified: Date
    }

    private func cachedFiles() throws -> [CachedFile] {
        guard let enumerator = FileManager.default.enumerator(
            at: rootDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var files: [CachedFile] = []
        for case let url as URL in enumerator {
            let values: URLResourceValues
            do {
                values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
            } catch {
                throw SubtitleFileCacheError.io
            }
            guard values.isRegularFile == true else {
                continue
            }
            files.append(CachedFile(
                url: url,
                size: values.fileSize ?? 0,
                modified: values.contentModificationDate ?? .distantPast
            ))
        }
        return files
    }
}
