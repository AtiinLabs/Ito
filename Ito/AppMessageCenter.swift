import Combine
import Foundation

enum AppMessageKind: Equatable {
    case browseUpdateFailed
    case browseDeleteFailed
    case browseDropLoadFailed
    case browseUnsupportedPluginFile
    case browsePluginDirectoryUnavailable
    case browseImportFailed(BrowseImportSource)
    case repositoryAdded
    case repositoryAlreadyAdded
    case repositoryAddFailed
    case repositoryRemoveFailed
    case repositoryRefreshFailed
    case repositorySourcesRefreshed
    case repositoryInstallFailed
    case debugLogsCopied
    case sourceLoadFailed
    case sourceSearchFailed
    case pluginSettingsLoadFailed
    case pluginSettingsPersistenceFailed
    case pluginSettingsReloadFailed
    case sourceArchivedPluginDeleteFailed
    case discoverDetailRefreshFailed
    case trackingPreferencePersistenceFailed
    case trackingRemoteUpdateFailed
    case trackingLinkPersistenceFailed
    case trackingUnlinkFailed
    case trackingExternalPageOpenFailed
    case mediaDetailLoadFailed
    case mediaDetailSaveFailed
    case mediaDetailUnsaveFailed
    case mediaDetailSaved(actionToken: UUID)
    case mediaDetailTrackerProgressFailed
    case mediaDetailChapterUnavailable(isEpisode: Bool)
    case mediaDetailChapterLocked(isEpisode: Bool)
    case mediaDetailChapterNotDownloaded
    case mediaDetailDownloadRefused
    case mediaDetailDownloadActionFailed
    case mediaDetailReplacementUnavailable
    /// A download was asked for while another batch was still being queued.
    case mediaDetailDownloadBatchBusy
    /// A download preset queued chapters; `alreadyStored` of its range were saved or queued before.
    case mediaDetailDownloadsQueued(queued: Int, alreadyStored: Int)
    case mediaDetailDownloadsQueuedMore(requested: Int, queued: Int, storedMeanwhile: Int)
    case mediaDetailNothingToDownload
    case mediaDetailEditionChoiceNotRemembered
    case mediaDetailEditionChoiceNotSaved
    case mediaDetailEditionChoiceUnreadable
    case mediaDetailEditionChoiceReadFailed(reviewing: Bool)
    case mediaDetailEditionChoiceChanged
    case mediaDetailPreferredGroupNotListed
    /// A chapter bookmark write failed. The bookmark may not have changed.
    case mediaDetailChapterBookmarkFailed
    /// Chapter bookmarks cannot be changed in this build. The bookmark was not written.
    case mediaDetailChapterBookmarkUnavailable
    /// A chapter could not be marked read or unread. The write may not have been saved.
    case mediaDetailChapterReadFailed
    /// Mark Previous as Read stopped partway; earlier chapters may already be marked and later ones were not.
    case mediaDetailMarkPreviousPartial
    /// The series' chapter bookmarks could not be reloaded. The bookmark state shown may be out of date.
    case mediaDetailChapterBookmarksLoadFailed
    /// The series is not bound to the server, so no server action could address it.
    case mediaDetailServerActionsNotBound
    /// The server's offered actions could not be loaded. Nothing ran.
    case mediaDetailServerActionsLoadFailed
    /// The server offers no action for the chosen chapters.
    case mediaDetailServerActionsNoneOffered
    /// A server action finished and reported done.
    case mediaDetailServerActionDone
    /// A server action finished and reported that it changed nothing.
    case mediaDetailServerActionNoChange
    /// The server accepted a server action as work that continues. It is not finished.
    case mediaDetailServerActionStarted
    /// A server action finished for some items and failed for others.
    case mediaDetailServerActionPartial(succeeded: Int, failed: Int)
    /// A server action's result could not be confirmed. It may or may not have applied.
    case mediaDetailServerActionUnknown
    /// A server action returned no result. It may or may not have reached the server.
    case mediaDetailServerActionNotFinished
    case libraryLayoutPersistenceFailed
    case librarySortPersistenceFailed
    case libraryItemRemovalFailed
    /// The series left the Library, but its downloads are still stored.
    case libraryDownloadsNotDeleted
    case libraryUpdateFailed
    case libraryNoUpdateSources
    case categoryCreateFailed
    case categoryRenameFailed
    case categoryDeleteFailed
    case categoryReorderFailed
    case categoryAssignmentFailed
    case categoryCreateAndAssignFailed
    case historyDeleteFailed
    case historyClearFailed
}

struct AppMessage: Identifiable, Equatable {
    let id: UUID
    let kind: AppMessageKind
}

struct AppMessagePresentation: Equatable {
    let style: ToastMessage.Style
    let title: String
    let detail: String?
    let actionTitle: String?
    let actionID: String?

    init(
        style: ToastMessage.Style,
        title: String,
        detail: String?,
        actionTitle: String? = nil,
        actionID: String? = nil
    ) {
        self.style = style
        self.title = title
        self.detail = detail
        self.actionTitle = actionTitle
        self.actionID = actionID
    }
}

extension AppMessageKind {
    var presentation: AppMessagePresentation {
        switch self {
        case .browseUpdateFailed:
            return .init(
                style: .error,
                title: String(localized: "Error", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "Update failed. Please try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .browseDeleteFailed:
            return .init(
                style: .error,
                title: String(localized: "Error", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "Failed to remove plugin. Please try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .browseDropLoadFailed:
            return .init(
                style: .error,
                title: String(localized: "Error", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "Failed to load dropped file.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .browseUnsupportedPluginFile:
            return .init(
                style: .error,
                title: String(localized: "Error", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "Please drop a valid .ito plugin file.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .browsePluginDirectoryUnavailable:
            return .init(
                style: .error,
                title: String(localized: "Error", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "Failed to access plugins directory.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .browseImportFailed(let source):
            let detail = source == .drop
                ? String(localized: "File copy error: The plugin could not be imported.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
                : String(localized: "URL Open error: The plugin could not be imported.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            return .init(
                style: .error,
                title: String(localized: "Error", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: detail
            )
        case .repositoryAdded:
            return .init(
                style: .success,
                title: String(localized: "Repository added", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: nil
            )
        case .repositoryAlreadyAdded:
            return .init(
                style: .info,
                title: String(localized: "Already added", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "This repository is already in your list.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .repositoryAddFailed:
            return .init(
                style: .error,
                title: String(localized: "Error", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "Failed to add repository. Please try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .repositoryRemoveFailed:
            return .init(
                style: .error,
                title: String(localized: "Error", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "Failed to remove repository. Please try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .repositoryRefreshFailed:
            return .init(
                style: .error,
                title: String(localized: "Error", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "Some repositories could not be refreshed. Please try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .repositorySourcesRefreshed:
            return .init(
                style: .success,
                title: String(localized: "Sources refreshed", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Toast title shown after the user refreshes every repository's source list and the refresh succeeds."),
                detail: nil
            )
        case .repositoryInstallFailed:
            return .init(
                style: .error,
                title: String(localized: "Error", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "Failed to install package. Please try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .debugLogsCopied:
            return .init(
                style: .success,
                title: String(localized: "Copied to clipboard", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: nil
            )
        case .sourceLoadFailed:
            return .init(
                style: .error,
                title: String(localized: "Failed to load source", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "Please try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .sourceSearchFailed:
            return .init(
                style: .error,
                title: String(localized: "Search failed", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "The source could not complete the search.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .pluginSettingsLoadFailed:
            return .init(
                style: .error,
                title: String(localized: "Settings unavailable", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "Plugin settings could not be loaded.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .pluginSettingsPersistenceFailed:
            return .init(
                style: .error,
                title: String(localized: "Settings not saved", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "The plugin setting could not be saved.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .pluginSettingsReloadFailed:
            return .init(
                style: .error,
                title: String(localized: "Settings reload failed", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "Plugin settings could not be reloaded.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .sourceArchivedPluginDeleteFailed:
            return .init(
                style: .error,
                title: String(localized: "Failed to remove plugin", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "Plugin removal encountered an error. Refresh plugin state before retrying.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .discoverDetailRefreshFailed:
            return .init(
                style: .error,
                title: String(localized: "Details unavailable", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "Full media details could not be refreshed. The available summary is still shown.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .trackingPreferencePersistenceFailed:
            return .init(
                style: .error,
                title: String(localized: "Preference not saved", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "Tracker sync settings could not be saved.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .trackingRemoteUpdateFailed:
            return .init(
                style: .error,
                title: String(localized: "Tracker not updated", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "The remote tracker entry could not be updated.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .trackingLinkPersistenceFailed:
            return .init(
                style: .error,
                title: String(localized: "Tracker link not saved", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "The remote entry changed, but its local link still needs to be saved.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .trackingUnlinkFailed:
            return .init(
                style: .error,
                title: String(localized: "Tracking not stopped", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "The local tracker link could not be removed.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .trackingExternalPageOpenFailed:
            return .init(
                style: .error,
                title: String(localized: "Tracker page unavailable", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "The tracker page could not be opened.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .mediaDetailLoadFailed:
            return .init(
                style: .error,
                title: String(localized: "Failed to load details", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "Please try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .mediaDetailSaveFailed:
            return .init(
                style: .error,
                title: String(localized: "Not saved", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "The library change could not be saved. Please try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .mediaDetailUnsaveFailed:
            return .init(
                style: .error,
                title: String(localized: "Still in library", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "The library change could not be saved. Please try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .mediaDetailSaved(let actionToken):
            return .init(
                style: .success,
                title: String(localized: "Saved to Uncategorized", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: nil,
                actionTitle: String(localized: "Move", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                actionID: actionToken.uuidString
            )
        case .mediaDetailTrackerProgressFailed:
            return .init(
                style: .error,
                title: String(localized: "Local progress not updated", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "Tracking succeeded, but local progress could not be saved.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .mediaDetailChapterUnavailable(let isEpisode):
            return .init(
                style: .info,
                title: isEpisode
                    ? String(localized: "Episode no longer listed", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
                    : String(localized: "Chapter no longer listed", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: isEpisode
                    ? String(localized: "The source no longer lists this episode.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
                    : String(localized: "The source no longer lists this chapter.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .mediaDetailChapterLocked(let isEpisode):
            return .init(
                style: .info,
                title: isEpisode
                    ? String(localized: "Episode locked", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
                    : String(localized: "Chapter locked", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: isEpisode
                    ? String(localized: "This episode is locked on the source.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
                    : String(localized: "This chapter is locked on the source.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .mediaDetailChapterNotDownloaded:
            return .init(
                style: .info,
                title: String(
                    localized: "This chapter isn't downloaded.",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Shown when a chapter has no offline copy and cannot be loaded: no installed source can load it, or the device is offline. Used as the reader's load-failure text and as a notice on the series details screen."
                ),
                detail: nil
            )
        case .mediaDetailDownloadRefused:
            return .init(
                style: .info,
                title: String(
                    localized: "This chapter can't be downloaded.",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: the chapter is locked, or its source can't be saved for offline reading."
                ),
                detail: nil
            )
        case .mediaDetailReplacementUnavailable:
            return .init(
                style: .info,
                title: String(
                    localized: "This copy can't be replaced.",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: a saved chapter cannot be replaced, because its source settings changed after it was saved or it was saved under another series."
                ),
                detail: String(
                    localized: "Delete the saved copy and download the chapter again.",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: what to do when a saved chapter cannot be replaced."
                )
            )
        case .mediaDetailDownloadActionFailed:
            return .init(
                style: .error,
                title: String(
                    localized: "Couldn't update the download",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: a Download, Cancel, Retry or Delete Download action did not take effect."
                ),
                detail: String(
                    localized: "The download could not be changed. Please try again.",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: detail for a download action that did not take effect."
                )
            )
        case .mediaDetailDownloadBatchBusy:
            return .init(
                style: .info,
                title: String(
                    localized: "Still queuing downloads",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: a download was tapped while an earlier download request was still being queued, so nothing was queued for the new one."
                ),
                detail: String(
                    localized: "Wait a moment, then download this again.",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: detail asking the user to repeat a download that was not queued because an earlier request was still being queued."
                )
            )
        case .mediaDetailDownloadsQueued(let queued, let alreadyStored):
            return .init(
                style: .success,
                title: String(
                    localized: "Queued \(queued) chapters",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: a download preset queued chapters. The placeholder is the number of chapters, which needs plural forms."
                ),
                detail: alreadyStored > 0
                    ? String(
                        localized: "\(alreadyStored) already saved or queued",
                        bundle: AppLocalization.bundle,
                        locale: AppLocalization.locale,
                        comment: "Series details: how many chapters of a download preset's range were already saved or queued. The placeholder is a number, which needs plural forms."
                    )
                    : nil
            )
        case .mediaDetailDownloadsQueuedMore(let requested, let queued, let storedMeanwhile):
            let requestedCount = requested.formatted(.number)
            return .init(
                style: .success,
                title: queued < requested
                    ? String(
                        localized: "Queued \(queued) of \(requestedCount) chapters",
                        bundle: AppLocalization.bundle,
                        locale: AppLocalization.locale,
                        comment: "Series details: Download More queued fewer chapters than requested. The first placeholder is the queued count and controls plural forms; the second is the locale-formatted requested total."
                    )
                    : String(
                        localized: "Queued \(queued) chapters",
                        bundle: AppLocalization.bundle,
                        locale: AppLocalization.locale,
                        comment: "Series details: a download queued chapters. The placeholder is the number of chapters, which needs plural forms."
                    ),
                detail: storedMeanwhile > 0
                    ? String(
                        localized: "\(storedMeanwhile) saved or queued in the meantime",
                        bundle: AppLocalization.bundle,
                        locale: AppLocalization.locale,
                        comment: "Series details: chapters of a Download More request became saved or queued before it was committed. The placeholder is a number, which needs plural forms."
                    )
                    : nil
            )
        case .mediaDetailNothingToDownload:
            return .init(
                style: .info,
                title: String(
                    localized: "Nothing new to download",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: a download preset found every chapter in its range already saved or queued, or none to download."
                ),
                detail: nil
            )
        case .mediaDetailEditionChoiceNotRemembered:
            return .init(
                style: .error,
                title: String(
                    localized: "Scanlator choice not remembered",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: the chosen scanlators could not be remembered for this series."
                ),
                detail: String(
                    localized: "Nothing was queued. Try again, or turn off Remember to use this choice for this batch only.",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Edition policy save failed. Batch-only authorization requires a separate explicit confirmation."
                )
            )
        case .mediaDetailEditionChoiceNotSaved:
            return .init(
                style: .error,
                title: String(
                    localized: "Scanlator choice not saved",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: the scanlators chosen for this series could not be saved."
                ),
                detail: String(
                    localized: "Your choice couldn't be stored. Please try again.",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: detail when the scanlators chosen for this series could not be saved."
                )
            )
        case .mediaDetailEditionChoiceUnreadable:
            return .init(
                style: .error,
                title: String(
                    localized: "Saved scanlator choice unavailable",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: the scanlators remembered for this series could not be read."
                ),
                detail: String(
                    localized: "Review this download before it starts.",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: detail when the scanlators remembered for this series cannot be read, so the download is shown for review instead of being queued."
                )
            )
        case .mediaDetailEditionChoiceReadFailed(let reviewing):
            return .init(
                style: .error,
                title: String(
                    localized: "Couldn't read the saved scanlator choice",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: reading the scanlators remembered for this series failed this time. The choice itself may be fine."
                ),
                detail: reviewing
                    ? String(
                        localized: "Review this download before it starts.",
                        bundle: AppLocalization.bundle,
                        locale: AppLocalization.locale,
                        comment: "Series details: detail when the scanlators remembered for this series cannot be read, so the download is shown for review instead of being queued."
                    )
                    : String(
                        localized: "Please try again.",
                        bundle: AppLocalization.bundle,
                        locale: AppLocalization.locale,
                        comment: "Series details: detail when the remembered scanlators could not be read and nothing was changed."
                    )
            )
        case .mediaDetailEditionChoiceChanged:
            return .init(
                style: .info,
                title: String(
                    localized: "Edition choice changed",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: a download choice or preview was made under a source, chapter list or edition policy that has since changed, so nothing was saved or queued."
                ),
                detail: String(
                    localized: "The source, chapter list or edition choice changed. Review again.",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: detail when a draft was invalidated before confirmation because the source, chapter list or edition policy changed; no changed plan was submitted automatically."
                )
            )
        case .mediaDetailPreferredGroupNotListed:
            return .init(
                style: .info,
                title: String(
                    localized: "Preferred group not listed",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: the group chosen for this series has no chapters in the source's current list, so nothing was queued. Does not claim the group stopped publishing."
                ),
                detail: String(
                    localized: "The source's current list has no chapters from it. Choose another group to continue.",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: detail when the preferred group is absent from the current chapter list; the user may change the group in the scanlator choice."
                )
            )
        case .mediaDetailChapterBookmarkFailed:
            return .init(
                style: .error,
                title: String(
                    localized: "Bookmark not saved",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: a chapter bookmark could not be saved on this device."
                ),
                detail: String(
                    localized: "Try again.",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: detail asking the user to retry a bookmark change that was not saved."
                )
            )
        case .mediaDetailChapterBookmarkUnavailable:
            return .init(
                style: .info,
                title: String(
                    localized: "Bookmarks unavailable",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: chapter bookmarks cannot be changed in this build."
                ),
                detail: String(
                    localized: "This chapter's bookmark was not changed.",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: detail stating a chapter bookmark was not changed because bookmarks are unavailable."
                )
            )
        case .mediaDetailChapterReadFailed:
            return .init(
                style: .error,
                title: String(
                    localized: "Read state not saved",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: a chapter could not be marked read or unread on this device."
                ),
                detail: String(
                    localized: "Try again.",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: detail asking the user to retry a read-state change that was not saved."
                )
            )
        case .mediaDetailMarkPreviousPartial:
            return .init(
                style: .error,
                title: String(
                    localized: "Some chapters may not be marked",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: Mark Previous as Read stopped before every earlier chapter was marked. Earlier ones may already be marked."
                ),
                detail: String(
                    localized: "Check the chapter list, then try again.",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: detail asking the user to check read state after Mark Previous as Read stopped partway."
                )
            )
        case .mediaDetailChapterBookmarksLoadFailed:
            return .init(
                style: .error,
                title: String(
                    localized: "Bookmarks not loaded",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: the chapter bookmarks for this series could not be reloaded."
                ),
                detail: String(
                    localized: "Bookmark states shown may be out of date. Reopen this series to load them again.",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: detail saying bookmark states on screen may be stale and how to reload them."
                )
            )
        case .mediaDetailServerActionsNotBound:
            return .init(
                style: .info,
                title: String(
                    localized: "Server actions aren't available",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: a server action cannot run because this series is not linked to the server."
                ),
                detail: String(
                    localized: "This series isn't linked to your server yet.",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: detail saying the series has no server link that a server action could use."
                )
            )
        case .mediaDetailServerActionsLoadFailed:
            return .init(
                style: .error,
                title: String(
                    localized: "Server actions not loaded",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: the actions the server offers could not be loaded."
                ),
                detail: String(
                    localized: "Nothing was changed. Try again.",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: detail saying no server action ran because the list of actions did not load."
                )
            )
        case .mediaDetailServerActionsNoneOffered:
            return .init(
                style: .info,
                title: String(
                    localized: "No server actions",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: the server offers no action for the chosen chapters."
                ),
                detail: nil
            )
        case .mediaDetailServerActionDone:
            return .init(
                style: .success,
                title: String(
                    localized: "Done on the server",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: a server action finished and the server reported it done."
                ),
                detail: nil
            )
        case .mediaDetailServerActionNoChange:
            return .init(
                style: .info,
                title: String(
                    localized: "Nothing changed on the server",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: a server action finished and the server reported that nothing needed to change."
                ),
                detail: nil
            )
        case .mediaDetailServerActionStarted:
            return .init(
                style: .info,
                title: String(
                    localized: "Started on the server",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: the server accepted a server action as work that is still running."
                ),
                detail: String(
                    localized: "It may not be finished yet. Nothing changed on this iPhone.",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: detail saying a started server action is not complete and did not change this device."
                )
            )
        case .mediaDetailServerActionPartial(let succeeded, let failed):
            return .init(
                style: .error,
                title: String(
                    localized: "Partly done on the server",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: a server action finished for some chapters and failed for others."
                ),
                detail: String(
                    localized: "\(succeeded) succeeded, \(failed) failed. Nothing was undone.",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: counts for a partly finished server action. The first placeholder is the number that succeeded and the second the number that failed; both need plural forms."
                )
            )
        case .mediaDetailServerActionUnknown:
            return .init(
                style: .error,
                title: String(
                    localized: "Server result not confirmed",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: the server's result for an action could not be confirmed."
                ),
                detail: String(
                    localized: "The server may or may not have applied it. Ito won't try again on its own. Check the server first.",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: detail telling the user an unconfirmed server action may have applied and will not be retried automatically."
                )
            )
        case .mediaDetailServerActionNotFinished:
            return .init(
                style: .error,
                title: String(
                    localized: "Server action didn't finish",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: a server action returned no result."
                ),
                detail: String(
                    localized: "Ito can't tell whether the server applied it. Check the server before trying again.",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Series details: detail saying the outcome of an unfinished server action is unknown."
                )
            )
        case .libraryLayoutPersistenceFailed:
            return .init(
                style: .error,
                title: String(localized: "Layout not saved", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "The library layout could not be saved. Please try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .librarySortPersistenceFailed:
            return .init(
                style: .error,
                title: String(localized: "Order not saved", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Message title: the Library's chosen order could not be saved."),
                detail: String(
                    localized: "The library order could not be saved. Please try again.",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Message detail: the Library's chosen order could not be saved, so it went back to the saved order."
                )
            )
        case .libraryItemRemovalFailed:
            return .init(
                style: .error,
                title: String(localized: "Still in library", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "The library item could not be removed. Please try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .libraryDownloadsNotDeleted:
            return .init(
                style: .error,
                title: String(
                    localized: "Downloads not deleted",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Library: a series was removed from the Library, but its saved chapters could not be deleted."
                ),
                detail: String(
                    localized: "Removed from Library. Its downloads couldn't be deleted; delete them in Downloads.",
                    bundle: AppLocalization.bundle,
                    locale: AppLocalization.locale,
                    comment: "Library: removal committed, then deleting the series' downloads failed. Never claims the removal was undone."
                )
            )
        case .libraryUpdateFailed:
            return .init(
                style: .error,
                title: String(localized: "Update check failed", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "The library update check could not finish. Please try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .libraryNoUpdateSources:
            return .init(
                style: .info,
                title: String(localized: "No sources installed", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "Install a source in Browse to check your library for updates.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .categoryCreateFailed:
            return .init(
                style: .error,
                title: String(localized: "List not created", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "Your list couldn't be created. Please try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .categoryRenameFailed:
            return .init(
                style: .error,
                title: String(localized: "List not renamed", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "Your list couldn't be renamed. Please try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .categoryDeleteFailed:
            return .init(
                style: .error,
                title: String(localized: "List not deleted", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "Your list couldn't be deleted. Please try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .categoryReorderFailed:
            return .init(
                style: .error,
                title: String(localized: "Lists not reordered", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "Your list order couldn't be saved. Please try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .categoryAssignmentFailed:
            return .init(
                style: .error,
                title: String(localized: "List assignment not saved", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "The list assignment couldn't be saved. Please try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .categoryCreateAndAssignFailed:
            return .init(
                style: .error,
                title: String(localized: "List not created", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "The new list and assignment couldn't be saved. Please try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .historyDeleteFailed:
            return .init(
                style: .error,
                title: String(localized: "History item not deleted", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "The history item couldn't be deleted. Please try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .historyClearFailed:
            return .init(
                style: .error,
                title: String(localized: "History not cleared", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                detail: String(localized: "Your history couldn't be cleared. Please try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        }
    }
}

@MainActor
final class AppMessageCenter: ObservableObject {
    @Published private(set) var currentMessage: AppMessage?

    private var queuedMessages: [AppMessage] = []
    private var mediaDetailActionItemIDs: [UUID: String] = [:]

    @discardableResult
    func publish(_ kind: AppMessageKind) -> UUID {
        let message = AppMessage(id: UUID(), kind: kind)
        if currentMessage == nil {
            currentMessage = message
        } else {
            queuedMessages.append(message)
        }
        return message.id
    }

    func dismiss(messageID: UUID) {
        guard let current = currentMessage, current.id == messageID else { return }
        if case .mediaDetailSaved(let actionToken) = current.kind {
            mediaDetailActionItemIDs.removeValue(forKey: actionToken)
        }
        self.currentMessage = queuedMessages.isEmpty ? nil : queuedMessages.removeFirst()
    }

    @discardableResult
    func publishMediaDetailSaved(itemID: String) -> UUID {
        let actionToken = UUID()
        mediaDetailActionItemIDs[actionToken] = itemID
        return publish(.mediaDetailSaved(actionToken: actionToken))
    }

    func mediaDetailItemID(forActionID actionID: String) -> String? {
        guard let token = UUID(uuidString: actionID) else { return nil }
        return mediaDetailActionItemIDs[token]
    }

    var queuedMessageCount: Int {
        queuedMessages.count
    }
}
