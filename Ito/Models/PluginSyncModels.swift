import Foundation
import GRDB
import ito_runner

// MARK: - Per-plugin sync directions

/// Topics a plugin may send to its server. Raw values are the bits stored in `pluginSyncConfig.outboundMask`
/// and carried by backups, so a bit never changes meaning.
nonisolated struct PluginSyncOutboundTopics: OptionSet, Hashable, Sendable {
    let rawValue: Int

    init(rawValue: Int) {
        self.rawValue = rawValue
    }

    static let library = Self(rawValue: 1 << 0)
    static let categories = Self(rawValue: 1 << 1)
    static let readState = Self(rawValue: 1 << 2)
    static let pageProgress = Self(rawValue: 1 << 3)
    static let bookmarks = Self(rawValue: 1 << 4)

    /// Every topic this build understands.
    static let supported: Self = [.library, .categories, .readState, .pageProgress, .bookmarks]

    /// Reads a stored mask. Bits this build does not know are dropped and a negative value is empty, so a
    /// mask written by a newer build or a damaged backup never turns a topic on.
    init(storedMask: Int64) {
        self = storedMask < 0 ? [] : Self(rawValue: Int(truncatingIfNeeded: storedMask)).intersection(.supported)
    }
}

/// Topics a plugin may apply from its server. Bits share their position with the outbound topic of the same
/// name. Bit 1 is never set: remote categories arrive with library membership, so `libraryAndCategories`
/// governs both.
nonisolated struct PluginSyncInboundTopics: OptionSet, Hashable, Sendable {
    let rawValue: Int

    init(rawValue: Int) {
        self.rawValue = rawValue
    }

    static let libraryAndCategories = Self(rawValue: 1 << 0)
    static let readState = Self(rawValue: 1 << 2)
    static let pageProgress = Self(rawValue: 1 << 3)
    static let bookmarks = Self(rawValue: 1 << 4)

    /// Every topic this build understands.
    static let supported: Self = [.libraryAndCategories, .readState, .pageProgress, .bookmarks]

    /// Reads a stored mask, dropping unknown bits; a negative value is empty.
    init(storedMask: Int64) {
        self = storedMask < 0 ? [] : Self(rawValue: Int(truncatingIfNeeded: storedMask)).intersection(.supported)
    }
}

/// The user's sync choices for one plugin. Every topic is off until the user turns it on. A choice is not
/// permission by itself: delivery also needs the plugin to declare the topic and current origin consent.
nonisolated struct PluginSyncConfiguration: Hashable, Sendable {
    let pluginId: String
    let outbound: PluginSyncOutboundTopics
    let inbound: PluginSyncInboundTopics

    /// Both masks are clamped to the supported topics.
    init(pluginId: String, outbound: PluginSyncOutboundTopics, inbound: PluginSyncInboundTopics) {
        self.pluginId = pluginId
        self.outbound = outbound.intersection(.supported)
        self.inbound = inbound.intersection(.supported)
    }

    /// The configuration of a plugin the user never configured.
    static func disabled(pluginId: String) -> Self {
        Self(pluginId: pluginId, outbound: [], inbound: [])
    }
}

/// What one configuration write changed. A later caller in the same transaction uses `disabledOutbound` to
/// discard that plugin's pending outbound work for those topics.
nonisolated struct PluginSyncConfigurationChange: Hashable, Sendable {
    let previous: PluginSyncConfiguration
    let current: PluginSyncConfiguration

    var disabledOutbound: PluginSyncOutboundTopics { previous.outbound.subtracting(current.outbound) }
    var enabledOutbound: PluginSyncOutboundTopics { current.outbound.subtracting(previous.outbound) }
    var disabledInbound: PluginSyncInboundTopics { previous.inbound.subtracting(current.inbound) }
    var enabledInbound: PluginSyncInboundTopics { current.inbound.subtracting(previous.inbound) }
    var isEmpty: Bool { previous == current }
}

// MARK: - Category mapping

/// One user-chosen link between a plugin's remote category and a non-system Ito category.
///
/// A mapping with a `serverScopeId` belongs to that server identity and is the only kind delivery reads.
/// A mapping without one was restored from a backup and stays inert until the user binds it to the
/// current server; scoped lookups never see it.
nonisolated struct PluginCategoryMapping: Codable, Hashable, Sendable, FetchableRecord, TableRecord {
    static let databaseTableName = "pluginCategoryMapping"

    let pluginId: String
    let serverScopeId: String?
    let remoteCategoryId: String
    let remoteName: String
    let itoCategoryId: String

    var isRestoredUnbound: Bool { serverScopeId == nil }
}

nonisolated enum PluginCategoryMappingError: Error, Equatable, Sendable {
    case emptyRemoteCategoryId
    case emptyServerScopeId
    case unknownLocalCategory(itoCategoryId: String)
    /// The built-in "Uncategorized" list is never mapped.
    case systemCategory(itoCategoryId: String)
    /// The scope already maps this remote category; binding a restored mapping never overwrites it.
    case remoteCategoryAlreadyMapped(remoteCategoryId: String)
    case restoredMappingNotFound(remoteCategoryId: String)
}

// MARK: - Chapter bookmarks

/// One bookmarked chapter of one series, keyed by the series' durable identity and the plugin's chapter key.
nonisolated struct ChapterBookmarkID: Hashable, Sendable {
    let media: MediaIdentity
    let chapterKey: String
}

nonisolated struct ChapterBookmarkRecord: Codable, Hashable, Sendable, FetchableRecord, TableRecord {
    static let databaseTableName = "chapterBookmark"

    let pluginId: String
    let canonicalMediaId: String
    let mediaKind: MediaKind
    let chapterKey: String
    let createdAt: Date

    var id: ChapterBookmarkID {
        ChapterBookmarkID(
            media: MediaIdentity(pluginId: pluginId, canonicalMediaId: canonicalMediaId, mediaKind: mediaKind),
            chapterKey: chapterKey
        )
    }
}

/// The result of an explicit local bookmark edit. Only this path reports changes for outbound delivery;
/// remote additions report through a different type and never echo back.
nonisolated enum ChapterBookmarkLocalChange: Hashable, Sendable {
    case bookmarked
    case cleared
    case unchanged
}
