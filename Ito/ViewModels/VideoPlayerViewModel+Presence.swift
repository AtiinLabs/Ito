import Foundation
import ito_runner

extension VideoPlayerViewModel {
    func presentPresence(resetTimer: Bool) {
        guard isActive else { return }
        let anilistID = dependencies.tracker.videoPlayerAnilistID(for: mediaIdentity)
        let detailsURL = anilistID.map { "https://anilist.co/anime/\($0)" }
        let pluginName = dependencies.pluginMetadata
            .videoPlayerPluginDisplayName(for: pluginID) ?? String(localized: "Unknown Plugin", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        let subgroup = episode.lang?.uppercased() ?? String(localized: "Original", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Discord status: video in its original language")
        let episodeTitle = episode.title
            ?? String(localized: "Episode \(String(episode.chapterNumber ?? 0))", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Discord status: episode number")
        dependencies.presence.presentVideoPlayerPresence(
            VideoPlayerPresence(
                details: anime.title,
                state: String(localized: "Watching \(episodeTitle)", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Discord status: the episode being watched"),
                activityType: 3,
                detailsURL: detailsURL,
                largeImageText: String(localized: "Watching from \(subgroup) at \(pluginName)", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Discord status: language group, then source name"),
                imageURL: anime.cover,
                resetTimer: resetTimer
            )
        )
    }
}
