import Foundation
import GRDB
import ito_runner

/// Composes the subtitle finder and the series collaborators that the production player uses with it.
@MainActor
enum SubtitleFinderFactory {
    struct Components {
        let finder: any SubtitleFinding
        let seriesResolver: SubtitleSeriesResolver
        let choices: SubtitleSeriesChoiceStore
        let seriesSearch: @Sendable (String) async throws -> [AniListSeriesCandidate]
        let preferences: @MainActor () -> SubtitleFinderPreferences
        let providerConfigured: @Sendable () async -> Bool
    }

    static func makeProduction(
        databasePool: DatabasePool,
        settingsStore: AppSettingsStore,
        trackerManager: TrackerManager,
        authorities: AppNetworkAuthorityProvider
    ) -> Components {
        let subtitleRequestData: SubtitleProviderHTTP.RequestData = { request, limit in
            let transport = PolicyHTTPTransport(authority: authorities.authority(purpose: .foregroundReading))
            return try await transport.boundedData(for: request, limit: limit)
        }
        let subtitleCredentials = SubtitleCredentialStore()
        let openSubtitles = OpenSubtitlesSession(credentials: subtitleCredentials, requestData: subtitleRequestData)
        let subtitleFinder = SubtitleFinder(
            providers: [
                StremioOpenSubtitlesProvider(
                    requestData: subtitleRequestData,
                    offsetFileURL: StremioOpenSubtitlesProvider.defaultOffsetFileURL
                ),
                OpenSubtitlesProvider(session: openSubtitles),
                JimakuProvider(requestData: subtitleRequestData),
                SubDLProvider(requestData: subtitleRequestData)
            ],
            credentials: subtitleCredentials
        )
        let aniList = AniListSubtitleLookup(requestData: { request in
            let transport = PolicyHTTPTransport(authority: authorities.authority(purpose: .foregroundReading))
            return try await transport.boundedData(for: request, limit: SubtitleProviderHTTP.searchResponseLimit)
        })
        let choices = SubtitleSeriesChoiceStore(dbPool: databasePool)
        let subtitleSeriesResolver = SubtitleSeriesResolver(
            savedChoice: { media in
                try await choices.choice(for: media, family: SubtitleSeriesChoice.anilistFamily)?.providerSeriesKey
            },
            trackerAniList: { media in
                let id = await MainActor.run { trackerManager.videoPlayerAnilistID(for: media) }
                return id.flatMap { Int($0) }
            },
            trackerMAL: { media in
                await MainActor.run { trackerManager.videoPlayerMyAnimeListID(for: media) }
            },
            malToAniList: { malID in try await aniList.aniListID(forMALID: malID) },
            bangumiMAL: { _ in .none },
            titleMatch: { title in
                let candidates = try await aniList.searchSeries(title: title)
                return SubtitleSeriesResolver.titleMatchOutcome(title: title, candidates: candidates)
            }
        )
        return Components(
            finder: subtitleFinder,
            seriesResolver: subtitleSeriesResolver,
            choices: choices,
            seriesSearch: { title in try await aniList.searchSeries(title: title) },
            preferences: {
                SubtitleFinderPreferences(
                    autoFindMode: SubtitleAutoFindModePreference(rawValue: settingsStore.subtitleAutoFindMode) ?? .always,
                    languages: SubtitleFinderPreferences.languages(fromJSON: settingsStore.subtitleSearchLanguages),
                    allowTitleMatching: settingsStore.subtitleAllowTitleMatching,
                    useQuotaAutomatically: settingsStore.subtitleUseQuotaAutomatically,
                    disabledProviders: SubtitleFinderPreferences.disabledProviders(
                        fromJSON: settingsStore.subtitleProviderEnabled
                    )
                )
            },
            // The keyless OpenSubtitles route needs no setup, so searching is always possible.
            providerConfigured: { true }
        )
    }
}
