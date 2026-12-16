import Foundation
import ito_runner

@MainActor
protocol VideoPlayerProgressTracking: PluginCompletionScopeCapturing, AnyObject {
    func markEpisodeWatched(
        context: PluginCompletionContext,
        episodeID: String,
        episodeNumber: Float?
    ) async throws
    /// Seconds into `episodeID` where watching stopped, if it is the last episode watched.
    func savedPlaybackTime(media: MediaIdentity, episodeID: String) -> Double?
    func savePlaybackTime(_ seconds: Double, media: MediaIdentity, episodeID: String) async throws
}

extension ReadProgressManager: VideoPlayerProgressTracking {
    func markEpisodeWatched(
        context: PluginCompletionContext,
        episodeID: String,
        episodeNumber: Float?
    ) async throws {
        try await markAsWatched(
            context: context,
            episodeId: episodeID,
            episodeNum: episodeNumber
        )
    }

    func savedPlaybackTime(media: MediaIdentity, episodeID: String) -> Double? {
        savedPosition(media: media, chapterKey: episodeID)
    }

    func savePlaybackTime(_ seconds: Double, media: MediaIdentity, episodeID: String) async throws {
        try await savePosition(media: media, chapterKey: episodeID, position: seconds)
    }
}

@MainActor
protocol VideoPlayerHistoryRecording: AnyObject {
    func recordEpisode(of anime: Anime, episode: HistoryChapter, pluginID: String)
}

extension HistoryManager: VideoPlayerHistoryRecording {
    func recordEpisode(of anime: Anime, episode: HistoryChapter, pluginID: String) {
        recordAnime(anime, episode: episode, pluginId: pluginID)
    }
}

@MainActor
protocol VideoPlayerTrackerUpdating: AnyObject {
    func videoPlayerAnilistID(for media: MediaIdentity) -> String?
    func videoPlayerMyAnimeListID(for media: MediaIdentity) -> Int?
    func updateVideoProgress(
        media: MediaIdentity,
        progress: Int,
        shouldContinue: @escaping @MainActor () -> Bool
    ) async
}

extension VideoPlayerTrackerUpdating {
    func videoPlayerMyAnimeListID(for media: MediaIdentity) -> Int? { nil }
}

extension TrackerManager: VideoPlayerTrackerUpdating {
    func videoPlayerAnilistID(for media: MediaIdentity) -> String? {
        trackerId(for: media, providerId: "anilist")
    }

    func videoPlayerMyAnimeListID(for media: MediaIdentity) -> Int? {
        guard let value = trackerId(for: media, providerId: "myanimelist"),
              let id = MALMediaID(rawValue: value), id.kind == .anime else { return nil }
        return id.id
    }

    func updateVideoProgress(
        media: MediaIdentity,
        progress: Int,
        shouldContinue: @escaping @MainActor () -> Bool
    ) async {
        await updateProgress(media: media, progress: progress, shouldContinue: shouldContinue)
    }
}

nonisolated struct VideoPlayerPresence: Equatable, Sendable {
    let details: String
    let state: String
    let activityType: Int
    let detailsURL: String?
    let largeImageText: String
    let imageURL: String?
    let resetTimer: Bool
}

@MainActor
protocol VideoPlayerPresencePresenting: AnyObject {
    func presentVideoPlayerPresence(_ presence: VideoPlayerPresence)
    func clearVideoPlayerPresence()
}

extension DiscordRPCManager: VideoPlayerPresencePresenting {
    func presentVideoPlayerPresence(_ presence: VideoPlayerPresence) {
        setActivity(
            details: presence.details,
            state: presence.state,
            activityType: presence.activityType,
            detailsUrl: presence.detailsURL,
            largeImageText: presence.largeImageText,
            imageUrl: presence.imageURL,
            resetTimer: presence.resetTimer
        )
    }

    func clearVideoPlayerPresence() {
        clearActivity()
    }
}

@MainActor
protocol VideoPlayerPluginMetadataProviding: AnyObject {
    func videoPlayerPluginDisplayName(for pluginID: String) -> String?
}

extension PluginManager: VideoPlayerPluginMetadataProviding {
    func videoPlayerPluginDisplayName(for pluginID: String) -> String? {
        installedPlugins[pluginID]?.info.name
    }
}
