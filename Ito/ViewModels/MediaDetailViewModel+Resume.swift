import Foundation

extension MediaDetailViewModel {
    /// What Resume opens; a known lock on it is a boundary, not a reason to skip ahead.
    var resumeChapter: M.Chapter? {
        guard let candidate = resumeTarget?.chapter, !candidate.isPaywalled else { return nil }
        return candidate
    }

    /// Whether Resume starts a finished series over.
    var isResumeRereading: Bool {
        resumeTarget?.isRereading == true
    }

    var resumeTarget: MediaDetailResumeTarget<M.Chapter>? {
        MediaDetailResumeTarget(
            chapters: media.chapterList ?? [],
            lastReadKey: dependencies.progress.lastReadChapter(for: mediaIdentity),
            fallbackGroup: historyScanlator,
            fallbackGroupID: historyScanlatorID,
            useGroupIDs: dependencies.settings.askBeforeSwitchingGroups,
            isCompleted: media.isCompleted,
            isRead: isRead
        )
    }
}
