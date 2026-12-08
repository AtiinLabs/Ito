import GRDB

/// Invoked exactly once by v30. No second migration or competing epoch authority.
nonisolated enum PluginDeliverySchema {
    static let installationLocalTableReasons = Dictionary(uniqueKeysWithValues: [
        "pluginSyncOutbox", "pluginDeliveryEntry", "pluginDeliveryLease", "pluginSyncBaseline",
        "pluginSyncTombstone", "pluginSyncCursor", "pluginSyncEntryBinding"
    ].map { ($0, "Installation-local server/account delivery state; never restored or replayed from backups.") })

    static func install(_ db: Database) throws {
        try db.execute(sql: """
            ALTER TABLE pluginCompletionScope ADD COLUMN serverScopeId TEXT;
            ALTER TABLE pluginCompletionScope ADD COLUMN serverIdentity TEXT;
            ALTER TABLE pluginCompletionScope ADD COLUMN accountGeneration TEXT;
            CREATE UNIQUE INDEX pluginCompletionScope_server ON pluginCompletionScope(serverScopeId) WHERE serverScopeId IS NOT NULL;
            ALTER TABLE pluginCompletionOutbox ADD COLUMN serverScopeId TEXT;
            ALTER TABLE pluginCompletionOutbox ADD COLUMN intentSequence INTEGER CHECK(intentSequence > 0);
            ALTER TABLE pluginCompletionOutbox ADD COLUMN claimToken TEXT;
            ALTER TABLE pluginCompletionOutbox ADD COLUMN retireAfterSettlement INTEGER NOT NULL DEFAULT 0 CHECK(retireAfterSettlement IN (0, 1));
            CREATE INDEX pluginCompletionOutbox_scoped
                ON pluginCompletionOutbox(pluginId, serverScopeId, kind, mediaKey, intentSequence);
            CREATE TABLE pluginDeliveryEntry (
                pluginId TEXT NOT NULL,
                serverScopeId TEXT NOT NULL,
                mediaKind TEXT NOT NULL CHECK(mediaKind IN ('manga', 'novel', 'anime')),
                mediaKey TEXT NOT NULL,
                nextSequence INTEGER NOT NULL DEFAULT 0 CHECK(nextSequence >= 0),
                generation INTEGER NOT NULL DEFAULT 1 CHECK(generation > 0),
                localRevision INTEGER NOT NULL DEFAULT 0 CHECK(localRevision >= 0),
                mode TEXT NOT NULL DEFAULT 'active' CHECK(mode IN ('active', 'matching', 'blockedUnknown')),
                snapshotToken TEXT,
                PRIMARY KEY(pluginId, serverScopeId, mediaKind, mediaKey)
            );
            CREATE TABLE pluginDeliveryLease (
                pluginId TEXT NOT NULL,
                serverScopeId TEXT NOT NULL,
                resourceKey TEXT NOT NULL,
                token TEXT NOT NULL UNIQUE,
                owner TEXT NOT NULL CHECK(owner IN ('completion', 'sync', 'action', 'match', 'barrier')),
                epoch TEXT NOT NULL,
                entryGeneration INTEGER NOT NULL,
                state TEXT NOT NULL CHECK(state IN ('active', 'uncertain')),
                instanceId TEXT NOT NULL,
                mediaKind TEXT,
                mediaKey TEXT,
                CHECK((mediaKind IS NULL AND mediaKey IS NULL AND resourceKey = 'server') OR
                    (mediaKind IN ('manga', 'novel', 'anime') AND mediaKey IS NOT NULL AND resourceKey != 'server')),
                PRIMARY KEY(pluginId, serverScopeId, resourceKey)
            );
            CREATE TABLE pluginSyncOutbox (
                id INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL,
                pluginId TEXT NOT NULL,
                serverScopeId TEXT NOT NULL,
                canonicalMediaId TEXT NOT NULL,
                mediaKind TEXT NOT NULL CHECK(mediaKind IN ('manga', 'novel', 'anime')),
                mediaKey TEXT NOT NULL,
                topic TEXT NOT NULL CHECK(topic IN ('library', 'categories', 'read', 'page', 'bookmark')),
                unitKey TEXT NOT NULL DEFAULT '',
                originatingEpoch TEXT NOT NULL,
                intentSequence INTEGER NOT NULL CHECK(intentSequence > 0),
                revision INTEGER NOT NULL DEFAULT 1 CHECK(revision > 0),
                requestedRead INTEGER CHECK(requestedRead IN (0, 1)),
                readOrigin TEXT CHECK(readOrigin IN ('manual', 'markPrevious')),
                status TEXT NOT NULL CHECK(status IN ('pending', 'paused')),
                pauseReason TEXT,
                attemptCount INTEGER NOT NULL DEFAULT 0 CHECK(attemptCount >= 0),
                createdAt DATETIME NOT NULL,
                nextAttemptAt DATETIME NOT NULL,
                lastAttemptAt DATETIME,
                lastErrorCategory TEXT,
                claimToken TEXT,
                retireAfterSettlement INTEGER NOT NULL DEFAULT 0 CHECK(retireAfterSettlement IN (0, 1)),
                CHECK((topic = 'read' AND requestedRead IS NOT NULL AND readOrigin IS NOT NULL) OR
                    (topic != 'read' AND requestedRead IS NULL AND readOrigin IS NULL)),
                CHECK(topic != 'page' OR mediaKind = 'manga'),
                CHECK((status = 'pending' AND pauseReason IS NULL) OR (status = 'paused' AND pauseReason IS NOT NULL)),
                UNIQUE(pluginId, serverScopeId, mediaKind, mediaKey, topic, unitKey)
            );
            CREATE INDEX pluginSyncOutbox_eligible ON pluginSyncOutbox(status, nextAttemptAt);
            CREATE TABLE pluginSyncBaseline (
                pluginId TEXT NOT NULL, serverScopeId TEXT NOT NULL,
                mediaKind TEXT NOT NULL, mediaKey TEXT NOT NULL, unitKey TEXT NOT NULL,
                field TEXT NOT NULL CHECK(field IN ('library', 'read', 'page', 'bookmark')),
                value INTEGER NOT NULL, acknowledgedSequence INTEGER NOT NULL DEFAULT 0,
                observedAt DATETIME NOT NULL,
                PRIMARY KEY(pluginId, serverScopeId, mediaKind, mediaKey, unitKey, field)
            );
            CREATE INDEX pluginSyncBaseline_prune ON pluginSyncBaseline(pluginId, observedAt);
            CREATE TABLE pluginSyncTombstone (
                pluginId TEXT NOT NULL, serverScopeId TEXT NOT NULL,
                mediaKind TEXT NOT NULL, mediaKey TEXT NOT NULL, removedAt DATETIME NOT NULL,
                PRIMARY KEY(pluginId, serverScopeId, mediaKind, mediaKey)
            );
            CREATE TABLE pluginSyncCursor (
                pluginId TEXT NOT NULL, serverScopeId TEXT NOT NULL, cursorKey TEXT NOT NULL,
                watermark TEXT NOT NULL, updatedAt DATETIME NOT NULL,
                PRIMARY KEY(pluginId, serverScopeId, cursorKey)
            );
            CREATE TABLE pluginSyncEntryBinding (
                pluginId TEXT NOT NULL, serverScopeId TEXT NOT NULL,
                mediaKind TEXT NOT NULL, mediaKey TEXT NOT NULL, unitKey TEXT NOT NULL,
                canonicalMediaId TEXT NOT NULL, boundAt DATETIME NOT NULL,
                PRIMARY KEY(pluginId, serverScopeId, mediaKind, mediaKey, unitKey)
            );
            """)
        for event in ["INSERT", "UPDATE"] {
            try db.execute(sql: """
                CREATE TRIGGER pluginCompletionScope_sync_after_\(event.lowercased())
                AFTER \(event) ON pluginCompletionScope BEGIN
                    UPDATE pluginSyncOutbox SET status = 'paused', pauseReason = 'configurationChanged', revision = revision + 1
                    WHERE pluginId = NEW.pluginId AND
                        (originatingEpoch IS NOT NEW.epoch OR serverScopeId IS NOT NEW.serverScopeId);
                END;
                """)
        }
        try db.execute(sql: """
            CREATE TRIGGER pluginCompletionScope_sync_after_delete AFTER DELETE ON pluginCompletionScope BEGIN
                UPDATE pluginSyncOutbox SET status = 'paused', pauseReason = 'configurationChanged', revision = revision + 1
                WHERE pluginId = OLD.pluginId;
            END;
            """)
    }
}
