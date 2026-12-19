import Combine
import Foundation
import GRDB
import SwiftUI
import ito_runner

// MARK: - PRE-FLIGHT: Preferences

public enum LibraryLayoutStyle: Int {
    case tabbed = 0
    case sectioned = 1
}

// MARK: - PHASE 1: Models

public struct LibraryCategory: Codable, Identifiable, Hashable, Sendable, FetchableRecord, PersistableRecord {
    public var id: String
    public var name: String
    public var sortOrder: Int
    public var isSystemCategory: Bool
    public var createdAt: Date

    public init(id: String = UUID().uuidString, name: String, sortOrder: Int, isSystemCategory: Bool = false, createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.sortOrder = sortOrder
        self.isSystemCategory = isSystemCategory
        self.createdAt = createdAt
    }

    /// The name to show. The built-in list is stored as "Uncategorized" and cannot be
    /// renamed, so it shows in the user's language.
    public var displayName: String {
        isSystemCategory ? String(localized: "Uncategorized", bundle: AppLocalization.bundle, locale: AppLocalization.locale) : name
    }

    public enum Columns {
        public static let id = Column(CodingKeys.id)
        public static let name = Column(CodingKeys.name)
        public static let sortOrder = Column(CodingKeys.sortOrder)
        public static let isSystemCategory = Column(CodingKeys.isSystemCategory)
        public static let createdAt = Column(CodingKeys.createdAt)
    }
}

/// The identity used by a stored update-count baseline, not a release-event detector.
public enum ChapterCountBasis: String, Codable, Hashable, Sendable {
    case exactChapterKeys
    case unknown

    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: value) ?? .unknown
    }
}

// Ensure decoding from legacy JSON still works seamlessly while bridging to SQLite
public struct LibraryItem: Codable, Identifiable, Hashable, Sendable, FetchableRecord, PersistableRecord {
    public let id: String
    public let title: String
    public let coverUrl: String?
    public let pluginId: String
    public let isAnime: Bool
    public var pluginType: MediaKind?

    // We store the raw payload so we can easily instantiate an Anime/Manga/Novel object when the user clicks it.
    public let rawPayload: Data

    // AniList Tracker Mapping
    public var anilistId: Int?

    // v2: Smart Update Tracking
    public var status: String?
    public var lastCheckedAt: Date?
    public var lastUpdatedAt: Date?
    public var knownChapterCount: Int?
    // v23: nil on older rows/backups until a current nonempty catalog establishes the basis.
    public var knownChapterCountBasis: ChapterCountBasis?
    // v34: when the series joined the Library; set by the database on insert.
    public var addedAt: Date?

    public nonisolated var effectiveType: MediaKind {
        if let pt = pluginType { return pt }
        return isAnime ? .anime : .manga
    }

    public nonisolated var mediaIdentity: MediaIdentity {
        MediaIdentity(pluginId: pluginId, itemId: id, mediaKind: effectiveType)
    }

    public enum Columns {
        public static let id = Column(CodingKeys.id)
        public static let title = Column(CodingKeys.title)
        public static let coverUrl = Column(CodingKeys.coverUrl)
        public static let pluginId = Column(CodingKeys.pluginId)
        public static let isAnime = Column(CodingKeys.isAnime)
        public static let pluginType = Column(CodingKeys.pluginType)
        public static let rawPayload = Column(CodingKeys.rawPayload)
        public static let anilistId = Column(CodingKeys.anilistId)
        public static let status = Column(CodingKeys.status)
        public static let lastCheckedAt = Column(CodingKeys.lastCheckedAt)
        public static let lastUpdatedAt = Column(CodingKeys.lastUpdatedAt)
        public static let knownChapterCount = Column(CodingKeys.knownChapterCount)
        public static let knownChapterCountBasis = Column(CodingKeys.knownChapterCountBasis)
        public static let addedAt = Column(CodingKeys.addedAt)
    }

    // Identity only: mutable update-count metadata, including its basis, is not identity.
    public static func == (lhs: LibraryItem, rhs: LibraryItem) -> Bool {
        return lhs.id == rhs.id && lhs.anilistId == rhs.anilistId
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(anilistId)
    }
}

public struct ItemCategoryLink: Codable, Hashable, Sendable, FetchableRecord, PersistableRecord {
    public let itemId: String
    public let categoryId: String
    public let addedAt: Date

    public init(itemId: String, categoryId: String, addedAt: Date = Date()) {
        self.itemId = itemId
        self.categoryId = categoryId
        self.addedAt = addedAt
    }

    public enum Columns {
        public static let itemId = Column(CodingKeys.itemId)
        public static let categoryId = Column(CodingKeys.categoryId)
        public static let addedAt = Column(CodingKeys.addedAt)
    }
}

/// Which reader recorded a history row, and so what its saved position counts.
public enum HistoryReaderFormat: String, Codable, Sendable {
    /// Manga pages; the position is a page index.
    case pages
    /// Text; the position is an offset into the chapter's text.
    case text
    /// Video; the position is a time in seconds.
    case video
}

// MARK: - Reading History Record

public struct ReadingHistoryRecord: Codable, Identifiable, Hashable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "readingHistory"

    public var id: String
    public var libraryItemId: String?
    public var mediaKey: String
    public var title: String
    public var coverUrl: String?
    public var pluginId: String
    public var mediaKind: MediaKind
    public var chapterKey: String
    /// The chapter's own title; nil when the source gives none. Rows written before v17 hold the
    /// chapter key here when the chapter had no title.
    public var chapterTitle: String?
    /// The chapter or episode number; nil when the source gives none and for rows before v17.
    public var chapterNumber: Double?
    /// The volume the chapter belongs to, for series whose chapter numbers restart each volume.
    public var volume: Double?
    /// The scanlation group, or for episodes the language (such as "SUB" or "DUB").
    public var scanlator: String?
    /// The source-provided group identity; null for legacy, imported, and anime rows.
    public var scanlatorID: String?
    /// The reader the chapter was opened in; nil for rows before v17.
    public var format: HistoryReaderFormat?
    /// Loaded novel body length in the same UTF-16 units as its saved offset. Unknown for old rows.
    public var textLength: Int?
    public var readAt: Date

    public init(
        id: String = UUID().uuidString,
        libraryItemId: String? = nil,
        mediaKey: String,
        title: String,
        coverUrl: String?,
        pluginId: String,
        mediaKind: MediaKind,
        chapterKey: String,
        chapterTitle: String?,
        chapterNumber: Double? = nil,
        volume: Double? = nil,
        scanlator: String? = nil,
        scanlatorID: String? = nil,
        format: HistoryReaderFormat? = nil,
        textLength: Int? = nil,
        readAt: Date = Date()
    ) {
        self.id = id
        self.libraryItemId = libraryItemId
        self.mediaKey = mediaKey
        self.title = title
        self.coverUrl = coverUrl
        self.pluginId = pluginId
        self.mediaKind = mediaKind
        self.chapterKey = chapterKey
        self.chapterTitle = chapterTitle
        self.chapterNumber = chapterNumber
        self.volume = volume
        self.scanlator = scanlator
        self.scanlatorID = scanlatorID
        self.format = format
        self.textLength = textLength
        self.readAt = readAt
    }

    public enum Columns {
        public static let id = Column(CodingKeys.id)
        public static let libraryItemId = Column(CodingKeys.libraryItemId)
        public static let mediaKey = Column(CodingKeys.mediaKey)
        public static let title = Column(CodingKeys.title)
        public static let coverUrl = Column(CodingKeys.coverUrl)
        public static let pluginId = Column(CodingKeys.pluginId)
        public static let mediaKind = Column(CodingKeys.mediaKind)
        public static let chapterKey = Column(CodingKeys.chapterKey)
        public static let chapterTitle = Column(CodingKeys.chapterTitle)
        public static let chapterNumber = Column(CodingKeys.chapterNumber)
        public static let volume = Column(CodingKeys.volume)
        public static let scanlator = Column(CodingKeys.scanlator)
        public static let scanlatorID = Column(CodingKeys.scanlatorID)
        public static let format = Column(CodingKeys.format)
        public static let textLength = Column(CodingKeys.textLength)
        public static let readAt = Column(CodingKeys.readAt)
    }
}

// MARK: - Theme Cache Record

public struct ThemeCacheRecord: Codable, Identifiable, Hashable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "themeCache"

    public var id: String { mediaKey }
    public var mediaKey: String
    public var dominantHex: String
    public var secondaryHex: String

    public init(mediaKey: String, dominantHex: String, secondaryHex: String) {
        self.mediaKey = mediaKey
        self.dominantHex = dominantHex
        self.secondaryHex = secondaryHex
    }

    public enum Columns {
        public static let mediaKey = Column("mediaKey")
        public static let dominantHex = Column("dominantHex")
        public static let secondaryHex = Column("secondaryHex")
    }
}

// MARK: - Associations
extension LibraryItem {
    static let itemCategoryLinks = hasMany(ItemCategoryLink.self)
    static let categories = hasMany(LibraryCategory.self, through: itemCategoryLinks, using: ItemCategoryLink.category)
}

extension LibraryCategory {
    static let itemCategoryLinks = hasMany(ItemCategoryLink.self)
    static let items = hasMany(LibraryItem.self, through: itemCategoryLinks, using: ItemCategoryLink.item)
}

extension ItemCategoryLink {
    static let item = belongsTo(LibraryItem.self)
    static let category = belongsTo(LibraryCategory.self)
}
