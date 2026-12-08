import Combine
import Foundation
import ito_runner

/// A run of consecutive chapters, by number. A run of one chapter has equal ends.
struct MediaDetailChapterRange: Equatable, Hashable {
    let first: Double
    let last: Double
}

/// What Mark Previous as Read would do for one chapter: which earlier chapters it marks, and how many of the
/// earlier chapters are already read.
struct MediaDetailMarkPreviousPreview: Equatable {
    let unreadCount: Int
    let alreadyReadCount: Int
    /// The unread chapters it marks, as runs of consecutive chapters in reading order. A run ends where an
    /// already-read chapter sits between two unread ones.
    let ranges: [MediaDetailChapterRange]
}

extension MediaDetailViewModel {
    /// The series' chapters in reading order: ascending by number, unnumbered chapters last, source order kept
    /// among equal numbers. Non-finite numbers count as unnumbered.
    var chaptersInReadingOrder: [ito_runner.Chapter] {
        let chapters = (media.chapterList ?? []).map { chapter in
            ito_runner.Chapter(
                key: chapter.key,
                title: chapter.title,
                chapter: chapter.chapterNumber.flatMap { $0.isFinite ? Double($0) : nil }
            )
        }
        return chapters.enumerated().sorted { lhs, rhs in
            switch (lhs.element.chapter, rhs.element.chapter) {
            case let (left?, right?): return left == right ? lhs.offset < rhs.offset : left < right
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return lhs.offset < rhs.offset
            }
        }
        .map(\.element)
    }

    /// Read state for a chapter in the reading-order list, using the same number the progress store keys by.
    private func isStoredAsRead(_ chapter: ito_runner.Chapter) -> Bool {
        dependencies.progress.isRead(
            media: mediaIdentity,
            chapterID: chapter.key,
            chapterNumber: chapter.chapter.map(Float.init)
        )
    }

    /// Whether this series' bookmarks, loaded for this very series, hold the chapter. Keys loaded for another
    /// series, such as before a relink, are never shown.
    func isBookmarked(_ chapter: M.Chapter) -> Bool {
        bookmarkReload.loadedIdentity == mediaIdentity
            && dependencies.chapterBookmarks.bookmarkedChapterKeys.contains(chapter.key)
    }

    /// Writes the bookmark state the user chose. The write is idempotent, so a stale display cannot flip it.
    func setBookmarked(_ bookmarked: Bool, for chapter: M.Chapter) async {
        do {
            try await dependencies.chapterBookmarks.setChapterBookmarked(
                bookmarked,
                media: mediaIdentity,
                mediaKey: media.key,
                chapterKey: chapter.key
            )
        } catch is ChapterBookmarkUnavailableError {
            presentChapterActionMessage(.chapterBookmarkUnavailable)
        } catch {
            presentChapterActionMessage(.chapterBookmarkFailed)
        }
    }

    /// Reloads the series' bookmarks from their store through the fenced reload. A failed reload is reported, and
    /// the previous display stays.
    func refreshChapterBookmarks() async {
        await bookmarkReload.reload(
            identity: mediaIdentity,
            service: dependencies.chapterBookmarks
        ) { [weak self] in
            self?.presentChapterActionMessage(.chapterBookmarksLoadFailed)
        }
    }

    /// Subscriptions of the chapter bookmarks and server actions, set up once the screen's state exists.
    func wireChapterActions() -> [AnyCancellable] {
        serverActions.host = self
        let relays = [serverActions.objectWillChange, bookmarkReload.objectWillChange]
            .map { $0.sink { [weak self] in self?.objectWillChange.send() } }
        return relays + [
            dependencies.chapterBookmarks.bookmarksPublisher
                .sink { [weak self] in self?.objectWillChange.send() },
            // A series' bookmarks load for its identity, including the first one, and reload after a relink.
            Self.seriesIdentities(of: $media, pluginID: pluginID)
                .sink { [weak self] _ in Task { await self?.refreshChapterBookmarks() } },
            // A relink moves the screen to another series; nothing offered or selected for the old one carries over.
            Self.seriesIdentities(of: $media, pluginID: pluginID)
                .dropFirst()
                .sink { [weak self] _ in self?.serverActions.reset() },
            // Chapters the series stops listing leave the selection, so the exact set sent is the set shown.
            $media
                .dropFirst()
                .sink { [weak self] media in
                    self?.serverActions.prune(toListed: Set((media.chapterList ?? []).map(\.key)))
                }
        ]
    }

    /// Marks one chapter read or unread through the transactional read-state store. It records the sync intent
    /// and does not invoke trackers.
    func setChapterRead(_ read: Bool, for chapter: M.Chapter) async {
        do {
            try await dependencies.progress.setChapterRead(
                read,
                media: mediaIdentity,
                mediaKey: media.key,
                chapterKey: chapter.key,
                knownChapters: readingOrderChapterRefs
            )
        } catch {
            presentChapterActionMessage(.chapterReadFailed)
        }
    }

    /// The effect of Mark Previous as Read for this chapter, or nil when the chapter has no number to order by.
    func markPreviousPreview(for chapter: M.Chapter) -> MediaDetailMarkPreviousPreview? {
        let ordered = chaptersInReadingOrder
        guard let index = ordered.firstIndex(where: { $0.key == chapter.key }),
              ordered[index].chapter != nil else { return nil }
        var unread = 0
        var alreadyRead = 0
        var ranges: [MediaDetailChapterRange] = []
        var openRun: (first: Double, last: Double)?
        func closeRun() {
            if let run = openRun { ranges.append(MediaDetailChapterRange(first: run.first, last: run.last)) }
            openRun = nil
        }
        for earlier in ordered[..<index] {
            if isStoredAsRead(earlier) {
                alreadyRead += 1
                closeRun()
            } else {
                unread += 1
                // Everything before a numbered chapter in reading order is numbered.
                let number = earlier.chapter ?? 0
                openRun = (openRun?.first ?? number, number)
            }
        }
        closeRun()
        return MediaDetailMarkPreviousPreview(unreadCount: unread, alreadyReadCount: alreadyRead, ranges: ranges)
    }

    /// Marks every earlier chapter read. Each chapter is one transactional write, so a failure can leave some
    /// earlier chapters marked; the message says so rather than claiming a rollback.
    func markPreviousAsRead(before chapter: M.Chapter) async {
        let ordered = chaptersInReadingOrder
        guard let index = ordered.firstIndex(where: { $0.key == chapter.key }),
              ordered[index].chapter != nil else { return }
        do {
            try await dependencies.progress.markPreviousChaptersRead(
                media: mediaIdentity,
                mediaKey: media.key,
                beforeChapterKey: chapter.key,
                orderedKnownChapters: readingOrderChapterRefs
            )
        } catch {
            presentChapterActionMessage(.markPreviousPartial)
        }
    }

    /// What the server read-state row of the preview says, or nil when the sync state cannot be read. Nil shows
    /// no row rather than a guess.
    func readSyncStatus() async -> MediaDetailReadSyncStatus? {
        guard let status = try? await dependencies.serverState.readSyncStatus(
            media: mediaIdentity,
            mediaKey: media.key
        ) else { return nil }
        return status
    }

    /// The chapters in reading order as the sync and action services address them.
    var readingOrderChapterRefs: [ChapterRef] {
        chaptersInReadingOrder.map { ChapterRef(key: $0.key, number: $0.chapter) }
    }

    /// After the series was read live from the source: lets the server seam tie it, with its chapter keys, to the
    /// current server and run the entry pull, so read state, bookmarks and server actions can address it. The
    /// seam reports nothing, so the bookmarks are reloaded afterwards for anything the pull merged.
    func bindServerEntry(loaded: M) async {
        let identity = mediaIdentity
        await dependencies.serverState.detailLoaded(
            media: identity,
            mediaKey: loaded.key,
            chapterKeys: (loaded.chapterList ?? []).map(\.key)
        )
        if mediaIdentity == identity { await refreshChapterBookmarks() }
    }

    // MARK: Server actions

    /// Changes when the server's offers must be loaded again: the series, or its chapters becoming known. Nil
    /// while the series cannot be addressed, such as offline or without a loaded source.
    var serverActionsProbeID: String? {
        guard detailLoadState == .content, !isOffline else { return nil }
        return "\(media.key)|\(media.chapterList?.count ?? 0)"
    }

    func probeServerActions() async {
        await serverActions.probe()
    }

    /// The keys chosen in selection mode, in the order the series lists them.
    var selectedServerChapterKeys: [String] {
        chaptersInReadingOrder.map(\.key).filter { serverActions.selectedKeys.contains($0) }
    }

    /// Opens the picker of the actions the server offers for the selected chapters.
    func chooseServerActionsForSelection() async {
        let keys = selectedServerChapterKeys
        guard !keys.isEmpty else { return }
        await serverActions.chooseActions(for: .chapters(keys))
    }

    func chooseServerActions(for chapter: M.Chapter) async {
        await serverActions.chooseActions(for: .chapter(chapter.key))
    }

    private var serverKind: MediaKindWire {
        switch media.mediaKind {
        case .manga: return .manga
        case .anime: return .anime
        case .novel: return .novel
        }
    }

    /// Presents a chapter-action message only while this screen may still show output.
    fileprivate func presentChapterActionMessage(_ message: MediaDetailMessage) {
        guard mayPresentUserOutput else { return }
        messagePresenter.present(message)
    }

    fileprivate var currentServerActionsSubject: MediaDetailServerActionsSubject {
        MediaDetailServerActionsSubject(
            pluginID: pluginID,
            identity: mediaIdentity,
            mediaKey: media.key,
            kind: serverKind,
            inLibrary: isSaved,
            chapters: readingOrderChapterRefs
        )
    }
}

extension MediaDetailViewModel: MediaDetailServerActionsHost {
    var serverActionsSubject: MediaDetailServerActionsSubject? {
        currentServerActionsSubject
    }

    func serverActionsPresent(_ message: MediaDetailMessage) {
        presentChapterActionMessage(message)
    }

    func serverActionsReload() async -> Bool {
        await refresh()
        return detailLoadState == .content
    }
}
