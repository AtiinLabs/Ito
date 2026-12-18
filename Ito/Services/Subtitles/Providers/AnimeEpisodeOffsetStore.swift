import Foundation

/// The Kometa season and episode offset for one AniList entry. `season` is Kometa's raw `tvdb_season`: -1 means
/// absolute numbering and 0 means specials, and the caller decides what to do with those.
nonisolated struct AnimeEpisodeOffset: Hashable, Sendable {
    let season: Int?
    let episodeOffset: Int
}

/// Split-cour episode offsets from Kometa's Anime-IDs table. The table is kept in memory, cached on disk for a week,
/// and downloaded at most once at a time. A failed load is retried at most once per ten minutes.
actor AnimeEpisodeOffsetStore {
    static let sourceHost = "raw.githubusercontent.com"
    static let sourceURLString = "https://raw.githubusercontent.com/Kometa-Team/Anime-IDs/master/anime_ids.json"
    static let downloadLimit = 8 * 1024 * 1024
    static let maximumFileAge: TimeInterval = 7 * 24 * 60 * 60
    static let retryInterval: TimeInterval = 10 * 60
    static let minimumEntryCount = 5_000

    private let http: SubtitleProviderHTTP
    private let fileURL: URL?
    private let now: @Sendable () -> Date
    private var table: [Int: AnimeEpisodeOffset]?
    private var inFlight: Task<[Int: AnimeEpisodeOffset]?, Never>?
    private var lastFailure: Date?

    init(http: SubtitleProviderHTTP, fileURL: URL?, now: @escaping @Sendable () -> Date = { Date() }) {
        self.http = http
        self.fileURL = fileURL
        self.now = now
    }

    /// Nil when the table is unavailable. When the table is available but has no record for the entry, the result is
    /// `season: nil, episodeOffset: 0`.
    func offset(forAniListID aniListID: Int) async -> AnimeEpisodeOffset? {
        guard let table = await loadedTable() else { return nil }
        return table[aniListID] ?? AnimeEpisodeOffset(season: nil, episodeOffset: 0)
    }

    private func loadedTable() async -> [Int: AnimeEpisodeOffset]? {
        if let table { return table }
        if let inFlight { return await inFlight.value }
        if let lastFailure, now().timeIntervalSince(lastFailure) < Self.retryInterval { return nil }
        let task = Task { await self.readOrDownload() }
        inFlight = task
        let loaded = await task.value
        inFlight = nil
        if let loaded {
            table = loaded
            lastFailure = nil
        } else {
            lastFailure = now()
        }
        return loaded
    }

    /// A fresh cached file, then a download, then any cached file regardless of age.
    private func readOrDownload() async -> [Int: AnimeEpisodeOffset]? {
        if let cached = readFile(maximumAge: Self.maximumFileAge) { return cached }
        if let downloaded = await download() { return downloaded }
        return readFile(maximumAge: nil)
    }

    private func readFile(maximumAge: TimeInterval?) -> [Int: AnimeEpisodeOffset]? {
        guard let fileURL else { return nil }
        if let maximumAge {
            guard let modified = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                  now().timeIntervalSince(modified) < maximumAge else {
                return nil
            }
        }
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return Self.table(fromJSON: data)
    }

    private func download() async -> [Int: AnimeEpisodeOffset]? {
        guard let url = URL(string: Self.sourceURLString),
              let data = try? await http.get(url, authorization: nil, accept: "application/json", limit: Self.downloadLimit),
              let downloaded = Self.table(fromJSON: data) else {
            return nil
        }
        write(data)
        return downloaded
    }

    /// Writes the raw bytes that passed validation. A write failure only skips the disk cache.
    private func write(_ data: Data) {
        guard let fileURL else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }

    /// Nil when the JSON does not decode or has fewer than `minimumEntryCount` entries.
    private static func table(fromJSON data: Data) -> [Int: AnimeEpisodeOffset]? {
        guard let records = try? SubtitleProviderJSON.decode([String: KometaRecord?].self, from: data) else { return nil }
        let table = compactTable(records)
        return table.count >= minimumEntryCount ? table : nil
    }

    /// Keeps only records with an AniList id. An AniList id that two records map to with different offsets is dropped,
    /// so the result does not depend on dictionary order.
    private static func compactTable(_ records: [String: KometaRecord?]) -> [Int: AnimeEpisodeOffset] {
        var table: [Int: AnimeEpisodeOffset] = [:]
        var ambiguous = Set<Int>()
        for case let record? in records.values {
            guard let aniListID = record.anilistID else { continue }
            let offset = AnimeEpisodeOffset(season: record.tvdbSeason, episodeOffset: record.tvdbEpoffset ?? 0)
            if let existing = table[aniListID], existing != offset {
                ambiguous.insert(aniListID)
            }
            table[aniListID] = offset
        }
        for aniListID in ambiguous {
            table.removeValue(forKey: aniListID)
        }
        return table
    }
}

private nonisolated struct KometaRecord: Decodable, Sendable {
    let anilistID: Int?
    let tvdbSeason: Int?
    let tvdbEpoffset: Int?

    private enum CodingKeys: String, CodingKey {
        case anilistID = "anilist_id"
        case tvdbSeason = "tvdb_season"
        case tvdbEpoffset = "tvdb_epoffset"
    }
}
