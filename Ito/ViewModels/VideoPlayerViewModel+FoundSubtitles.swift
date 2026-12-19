import Foundation
import ito_runner

nonisolated enum SubtitleSearchState: Sendable {
    case idle
    case searching
    case results([SubtitleProviderOutcome])
    /// The series could not be identified without the person choosing it.
    case needsMatch
    case failed
}

/// The non-modal banner shown after an automatic subtitle choice. Never an alert.
nonisolated enum SubtitleFinderBannerState: Equatable, Sendable {
    case hidden
    /// Auto-pick selected a subtitle. `languageName` and `providerName` are localized display strings.
    case usingAuto(languageName: String, providerName: String)
    /// Found subtitles exist but none was picked.
    case chooseAvailable
}

/// The outcome of a found-subtitle download the person chose. Maps to inline copy in the search sheet.
nonisolated enum SubtitleDownloadFailure: Equatable, Sendable {
    case quotaExceeded
    case rateLimited
    case notSignedIn
    case network
    case unreadable
}

/// Tracks the latest found-subtitle download, so the search sheet can show progress and the result for one row.
nonisolated enum SubtitleDownloadPhase: Equatable, Sendable {
    case idle
    case downloading(SubtitleCandidateID)
    case applied(SubtitleCandidateID)
    case failed(SubtitleCandidateID, SubtitleDownloadFailure)
}

/// The subtitle choice made in this player session. The next episode honors it: Off stays off, a chosen source track
/// is matched by language and hardsub flag, and a found subtitle's language leads that episode's automatic search.
nonisolated enum SubtitleSessionChoice: Equatable, Sendable {
    case off
    case source(language: String, isHardsub: Bool)
    /// `language` is nil when the found subtitle's language is unknown; the next episode then skips automatic search.
    case found(language: SubtitleLanguage?)
}

extension VideoPlayerViewModel {
    /// Subtitle delays are stored in milliseconds and limited to one minute either way.
    static let subtitleDelayRange: ClosedRange<Double> = -60...60

    /// The providers Ito searches, in preference order. Both OpenSubtitles routes are built in; the others need the
    /// person's key.
    private static let searchedProviders: [SubtitleProviderID] = [.openSubtitlesStremio, .opensubtitles, .jimaku, .subdl]

    var subtitleSeriesTitle: String? {
        subtitleSeries?.identity.titles.first ?? anime.title
    }

    /// Whether this player can search for subtitles at all; false where no finder is composed (tests, previews).
    var canSearchSubtitles: Bool {
        dependencies.subtitleFinder != nil
    }

    var subtitleMatchedByTitle: Bool {
        subtitleSeries?.evidence == .titleMatch
    }

    // MARK: - Search

    /// Searches every configured provider for the current episode, resolving the series first.
    func searchSubtitles() {
        runSubtitleSearch(automatic: false)
    }

    func cancelSubtitleSearch() {
        subtitleSearchTask?.cancel()
        subtitleSearchTask = nil
        subtitleSearchGeneration &+= 1
        if case .searching = subtitleSearchState {
            subtitleSearchState = .idle
        }
    }

    /// Saves the person's series choice and searches again with it.
    func changeMatch(to aniListID: Int) {
        guard isActive, let store = dependencies.subtitleSeriesChoices else { return }
        let media = mediaIdentity
        subtitleSearchTask?.cancel()
        subtitleSearchGeneration &+= 1
        let generation = subtitleSearchGeneration
        subtitleSearchState = .searching
        subtitleSearchTask = Task { @MainActor [weak self] in
            do {
                try await store.saveChoice(
                    providerSeriesKey: String(aniListID),
                    seasonNumber: nil,
                    episodeOffset: 0,
                    family: SubtitleSeriesChoice.anilistFamily,
                    for: media,
                    chosenAt: Date()
                )
            } catch {
                guard let self, self.isCurrentSubtitleSearch(generation) else { return }
                self.subtitleSearchState = .failed
                return
            }
            guard let self, self.isCurrentSubtitleSearch(generation) else { return }
            self.runSubtitleSearch(automatic: false)
        }
    }

    /// Series candidates for the match picker, searched by title on AniList.
    func searchSeriesCandidates(title: String) async throws -> [AniListSeriesCandidate] {
        guard let search = dependencies.subtitleSeriesSearch else { return [] }
        let query = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        return try await search(query)
    }

    // MARK: - Selection

    /// Downloads, decodes and shows a found subtitle the person picked.
    func selectFoundSubtitle(_ candidate: SubtitleCandidate) {
        guard isActive else { return }
        subtitleUserChoseTrack = true
        subtitleSessionChoice = SubtitleSessionChoice.found(language: candidate.language)
        subtitleFinderState = .hidden
        downloadAndShow(candidate, automatic: false)
    }

    /// Shows a found subtitle that is already downloaded.
    func selectFoundSubtitle(_ found: FoundSubtitle) {
        guard isActive else { return }
        subtitleUserChoseTrack = true
        subtitleSessionChoice = SubtitleSessionChoice.found(language: found.candidate.language)
        pendingSubtitleSelection = nil
        setSubtitleDownloadPhase(.idle)
        subtitleFinderState = .hidden
        show(found)
    }

    func selectSourceSubtitle(_ subtitle: Anime.Subtitle?) {
        selectSubtitle(subtitle)
    }

    func selectSubtitle(_ subtitle: Anime.Subtitle?) {
        guard isActive else { return }
        subtitleUserChoseTrack = true
        if let subtitle {
            subtitleSessionChoice = SubtitleSessionChoice.source(language: subtitle.language, isHardsub: subtitle.isHardsub)
        } else {
            subtitleSessionChoice = SubtitleSessionChoice.off
        }
        pendingSubtitleSelection = nil
        setSubtitleDownloadPhase(.idle)
        subtitleFinderState = .hidden
        selectedSubtitleTrack = subtitle.map(VideoSubtitleTrack.source)
        guard let subtitle else {
            cancelSubtitleLoad(outcome: .cancelled)
            parsedSubtitles = []
            currentSubtitleCues = []
            subtitleIndex = nil
            publishSubtitleBurnIn()
            return
        }
        beginSubtitleLoad(subtitle)
    }

    /// The source track a new episode starts with. An explicit Off is kept. A chosen source track is matched by
    /// language and hardsub flag, falling back to the default track.
    func initialSourceSubtitle(in video: Anime.Video) -> Anime.Subtitle? {
        guard subtitleSessionChoice != SubtitleSessionChoice.off else { return nil }
        if case let .source(language, isHardsub)? = subtitleSessionChoice,
           let match = video.subtitles?.first(where: { $0.language == language && $0.isHardsub == isHardsub }) {
            return match
        }
        return video.subtitles?.first(where: { !$0.isHardsub }) ?? video.subtitles?.first
    }

    var isSearchingSubtitles: Bool {
        if case .searching = subtitleSearchState { return true }
        return false
    }

    var isShowingFoundSubtitle: Bool {
        if case .found? = selectedSubtitleTrack { return true }
        return false
    }

    var foundSubtitleDisplayName: String? {
        guard case let .found(found)? = selectedSubtitleTrack else { return nil }
        let language = Self.languageName(found.candidate.language)
        let provider = Self.providerName(found.candidate.provider)
        return String(
            localized: "\(language) · \(provider)",
            bundle: AppLocalization.bundle,
            locale: AppLocalization.locale,
            comment: "Label for the found subtitle currently shown: the language, then the subtitle provider. Example: English · OpenSubtitles"
        )
    }

    /// True when the delay is saved for this series, false when it only lasts this session.
    var subtitleDelayIsRemembered: Bool { subtitleSeriesTrusted }

    /// Delay has no effect on burned-in subtitles or when no subtitles are shown.
    var subtitleDelayApplies: Bool {
        guard let track = selectedSubtitleTrack else { return false }
        if case let .source(subtitle) = track { return !subtitle.isHardsub }
        return true
    }

    func acceptAutomaticSubtitle() {
        subtitleFinderState = .hidden
    }

    /// Dismissing the banner after an automatic choice returns to the source track the episode started with.
    func dismissAutomaticSubtitle() {
        let wasAutomatic: Bool
        if case .usingAuto = subtitleFinderState { wasAutomatic = true } else { wasAutomatic = false }
        subtitleFinderState = .hidden
        guard wasAutomatic, case .found? = selectedSubtitleTrack else { return }
        let source = selectedVideo?.subtitles?.first(where: { !$0.isHardsub })
        selectSubtitle(source)
    }

    // MARK: - Delay

    /// Shifts subtitle timing; positive values show subtitles later. Remembered per series when the match is trusted.
    func setSubtitleDelay(_ seconds: Double) {
        guard isActive, seconds.isFinite else { return }
        let clamped = min(max(seconds, Self.subtitleDelayRange.lowerBound), Self.subtitleDelayRange.upperBound)
        let rounded = (clamped * 10).rounded() / 10
        guard rounded != subtitleDelay else { return }
        subtitleDelay = rounded
        updateSubtitle(at: transport.position)
        persistSubtitleDelay(rounded)
    }

    private func persistSubtitleDelay(_ seconds: Double) {
        guard let store = dependencies.subtitleSeriesChoices, let series = subtitleSeries,
              Self.isTrusted(series.evidence) else { return }
        let media = mediaIdentity
        let milliseconds = Int((seconds * 1000).rounded())
        let aniListID = series.identity.aniListID
        subtitleDelayPersistTask?.cancel()
        subtitleDelayPersistTask = Task {
            let family = SubtitleSeriesChoice.anilistFamily
            do {
                if try await store.setDelay(milliseconds, family: family, for: media) { return }
                // No saved choice yet: record the trusted series so the delay has a row to live on.
                try await store.saveChoice(
                    providerSeriesKey: String(aniListID),
                    seasonNumber: nil,
                    episodeOffset: 0,
                    family: family,
                    for: media,
                    chosenAt: Date()
                )
                _ = try await store.setDelay(milliseconds, family: family, for: media)
            } catch {
                // The delay still applies to this playback; only remembering it failed.
            }
        }
    }

    // MARK: - Episode lifecycle

    /// Clears found subtitles and search state when the episode changes.
    func resetFoundSubtitles() {
        cancelSubtitleSearch()
        subtitleSearchState = .idle
        subtitleFinderState = .hidden
        foundSubtitles = []
        pendingSubtitleSelection = nil
        subtitleUserChoseTrack = false
        subtitleAutoPickDeferred = false
        setSubtitleDownloadPhase(.idle)
    }

    /// Called once the episode's source tracks are known: restores the saved delay and runs automatic search.
    func startAutomaticSubtitleSearchIfNeeded() {
        guard isActive else { return }
        refreshSubtitleProviderStatus()
        restoreSavedSubtitleDelay()
        let preferences = dependencies.subtitleFinderPreferences()
        guard preferences.autoFindMode != .off, allowsAutomaticSearch, dependencies.subtitleFinder != nil,
              Self.searchEpisode(for: episode)?.isSpecial == false else { return }
        if preferences.autoFindMode == .whenSourceHasNone, selectedVideo?.subtitles?.isEmpty == false { return }
        runSubtitleSearch(automatic: true)
    }

    /// Automatic search runs for a new episode unless the session chose a source track or Off. A found subtitle still
    /// allows it when its language is known, so that language leads the search.
    private var allowsAutomaticSearch: Bool {
        switch subtitleSessionChoice {
        case nil: return true
        case let .found(language)?: return language != nil
        case .source?, .off?: return false
        }
    }

    /// Languages for an automatic search. A found subtitle chosen this session goes first, and automatic pick uses only
    /// the first language, so it picks only that language.
    private func automaticLanguages(_ languages: [SubtitleLanguage]) -> [SubtitleLanguage] {
        guard case let .found(language?)? = subtitleSessionChoice else { return languages }
        return [language] + languages.filter { $0 != language }
    }

    private func refreshSubtitleProviderStatus() {
        guard let configured = dependencies.subtitleProviderConfigured else {
            hasConfiguredSubtitleProvider = false
            return
        }
        Task { @MainActor [weak self] in
            let value = await configured()
            self?.hasConfiguredSubtitleProvider = value
        }
    }

    private func restoreSavedSubtitleDelay() {
        guard let store = dependencies.subtitleSeriesChoices else { return }
        let media = mediaIdentity
        let generation = subtitleSearchGeneration
        Task { @MainActor [weak self] in
            let saved = try? await store.choice(for: media, family: SubtitleSeriesChoice.anilistFamily)
            guard let self, self.isActive, self.subtitleSearchGeneration == generation, let saved else { return }
            self.subtitleDelay = Double(saved.delayMilliseconds) / 1000
        }
    }

    /// Applies an automatic pick that was held back while Picture in Picture was active.
    func resumeDeferredAutomaticPickIfNeeded() {
        guard subtitleAutoPickDeferred, isActive, !pictureInPictureState.isActive,
              case let .results(outcomes) = subtitleSearchState,
              let target = Self.searchEpisode(for: episode) else { return }
        subtitleAutoPickDeferred = false
        applyAutomaticPick(outcomes, preferences: dependencies.subtitleFinderPreferences(), isSpecial: target.isSpecial)
    }

    // MARK: - Search pipeline

    private func runSubtitleSearch(automatic: Bool) {
        guard isActive, let finder = dependencies.subtitleFinder,
              let resolver = dependencies.subtitleSeriesResolver,
              let target = Self.searchEpisode(for: episode) else {
            if !automatic { subtitleSearchState = .failed }
            return
        }
        subtitleSearchTask?.cancel()
        subtitleSearchGeneration &+= 1
        let generation = subtitleSearchGeneration
        let preferences = dependencies.subtitleFinderPreferences()
        let searchLanguages = automatic ? automaticLanguages(preferences.languages) : preferences.languages
        let media = mediaIdentity
        let title = anime.title
        let episodeKey = episode.key
        subtitleSearchState = .searching
        refreshSubtitleProviderStatus()

        subtitleSearchTask = Task { @MainActor [weak self] in
            let resolution: SeriesResolution
            do {
                resolution = try await resolver.resolve(
                    media,
                    title: title,
                    titleMatchingEnabled: preferences.allowTitleMatching
                )
            } catch {
                guard let self, self.isCurrentSubtitleSearch(generation) else { return }
                self.subtitleSearchState = automatic ? .idle : .failed
                return
            }
            guard let self, self.isCurrentSubtitleSearch(generation) else { return }
            let series: SeriesIdentity?
            if case let .resolved(resolved, evidence) = resolution {
                self.subtitleSeries = (resolved, evidence)
                self.subtitleSeriesTrusted = Self.isTrusted(evidence)
                series = resolved
            } else {
                // Title-based providers still search; results are trusted only when their show title matches.
                self.subtitleSeries = nil
                self.subtitleSeriesTrusted = false
                series = nil
            }

            let providers = Self.searchedProviders.filter {
                preferences.isEnabled($0) && (!automatic || !$0.costsQuota || preferences.useQuotaAutomatically)
            }
            let titles = Self.searchTitles(series: series, fallback: title)
            let request = SubtitleSearchRequest(
                media: media,
                episodeKey: episodeKey,
                series: series,
                episode: EpisodeTarget(number: target.number, season: nil, evidence: .metadata),
                languages: searchLanguages,
                providers: providers,
                title: titles.first ?? title,
                alternateTitles: Array(titles.dropFirst())
            )
            let outcomes = await finder.search(request).map { Self.ranked($0, languages: searchLanguages) }
            guard self.isCurrentSubtitleSearch(generation) else { return }
            let found = outcomes.contains { if case let .candidates(_, list) = $0 { !list.isEmpty } else { false } }
            self.subtitleSearchState = !found && series == nil ? .needsMatch : .results(outcomes)
            if automatic {
                self.applyAutomaticPick(outcomes, preferences: preferences, isSpecial: target.isSpecial)
            }
        }
    }

    private func applyAutomaticPick(
        _ outcomes: [SubtitleProviderOutcome],
        preferences: SubtitleFinderPreferences,
        isSpecial: Bool
    ) {
        guard !subtitleUserChoseTrack, !isSpecial else { return }
        if case let .source(current)? = selectedSubtitleTrack {
            guard !current.isHardsub else {
                subtitleFinderState = .chooseAvailable
                return
            }
            // In Always mode, a soft track already in the first preferred language is kept.
            if preferences.autoFindMode == .always, let primary = automaticLanguages(preferences.languages).first,
               SubtitleLanguage(tag: current.language)?.matches(primary) == true {
                return
            }
        }
        let candidates = outcomes.flatMap { outcome -> [SubtitleCandidate] in
            if case let .candidates(_, list) = outcome { return list }
            return []
        }
        // Without a trusted series link, only results filed under this show's own title may be picked automatically.
        let trustedCandidates = subtitleSeriesTrusted
            ? candidates
            : candidates.filter { Self.titleMatches($0.featureTitle, titles: Self.searchTitles(series: nil, fallback: anime.title)) }
        guard !trustedCandidates.isEmpty else {
            subtitleFinderState = .chooseAvailable
            return
        }
        guard !pictureInPictureState.isActive else {
            // Never switch tracks while Picture in Picture shows the burned-in subtitles.
            subtitleAutoPickDeferred = true
            return
        }
        let pick = SubtitleAutoPickPolicy.pick(
            mode: preferences.autoFindMode,
            sourceHasSubtitles: selectedVideo?.subtitles?.isEmpty == false,
            seriesIsTrusted: true,
            candidates: trustedCandidates,
            languages: automaticLanguages(preferences.languages),
            isPictureInPicture: false
        )
        guard let pick else {
            subtitleFinderState = .chooseAvailable
            return
        }
        downloadAndShow(pick, automatic: true)
    }

    /// Titles to search with: the resolved series' titles first, else the source's own title.
    private static func searchTitles(series: SeriesIdentity?, fallback: String) -> [String] {
        var titles: [String] = []
        for title in (series?.titles ?? []) + [fallback] {
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !titles.contains(where: { normalizedTitle($0) == normalizedTitle(trimmed) }) else { continue }
            titles.append(trimmed)
        }
        return Array(titles.prefix(4))
    }

    private static func titleMatches(_ featureTitle: String?, titles: [String]) -> Bool {
        guard let featureTitle else { return false }
        let feature = normalizedTitle(featureTitle)
        return !feature.isEmpty && titles.contains { normalizedTitle($0) == feature }
    }

    /// Case-, accent- and punctuation-insensitive title key.
    private static func normalizedTitle(_ title: String) -> String {
        title.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init).joined()
    }

    private func downloadAndShow(_ candidate: SubtitleCandidate, automatic: Bool) {
        guard let finder = dependencies.subtitleFinder else { return }
        let selection = UUID()
        pendingSubtitleSelection = selection
        setSubtitleDownloadPhase(.downloading(candidate.id))
        let episodeNumber = Self.searchEpisode(for: episode)?.number
        subtitleDownloadTask?.cancel()
        subtitleDownloadTask = Task { @MainActor [weak self] in
            let found: FoundSubtitle
            do {
                let payload = try await finder.download(candidate)
                found = try await Task.detached(priority: .userInitiated) {
                    try Self.foundSubtitle(from: payload, episode: episodeNumber)
                }.value
            } catch {
                guard let self, self.pendingSubtitleSelection == selection else { return }
                self.pendingSubtitleSelection = nil
                if automatic {
                    self.subtitleFinderState = .chooseAvailable
                    self.setSubtitleDownloadPhase(.idle)
                } else {
                    self.setSubtitleDownloadPhase(.failed(candidate.id, Self.downloadFailure(error)))
                }
                return
            }
            guard let self, self.isActive, self.pendingSubtitleSelection == selection else { return }
            self.pendingSubtitleSelection = nil
            if automatic {
                guard !self.subtitleUserChoseTrack else {
                    self.setSubtitleDownloadPhase(.idle)
                    return
                }
                self.subtitleFinderState = .usingAuto(
                    languageName: Self.languageName(candidate.language),
                    providerName: Self.providerName(candidate.provider)
                )
                self.setSubtitleDownloadPhase(.idle)
            } else {
                self.setSubtitleDownloadPhase(.applied(candidate.id))
            }
            self.show(found)
        }
    }

    private func show(_ found: FoundSubtitle) {
        if !foundSubtitles.contains(where: { $0.candidate.id == found.candidate.id }) {
            foundSubtitles.append(found)
        }
        selectedSubtitleTrack = .found(found)
        beginFoundSubtitleLoad(found)
    }

    /// Maps a provider failure to the plain-language reason shown in the search sheet.
    private static func downloadFailure(_ error: any Error) -> SubtitleDownloadFailure {
        guard let providerError = error as? SubtitleProviderError else { return .unreadable }
        switch providerError {
        case .quotaExceeded: return .quotaExceeded
        case .rateLimited: return .rateLimited
        case .unauthorized, .notConfigured: return .notSignedIn
        case .network, .transportRefused, .httpStatus, .notFound, .invalidResponse: return .network
        case .decoding, .noCues, .unsupportedFormat, .payloadTooLarge, .invalidRequest: return .unreadable
        }
    }

    // MARK: - Helpers

    private func isCurrentSubtitleSearch(_ generation: UInt64) -> Bool {
        !Task.isCancelled && isActive && subtitleSearchGeneration == generation
    }

    private static func isTrusted(_ evidence: SeriesEvidence) -> Bool {
        switch evidence {
        case .trackerLink, .malIDLookup, .bangumiUnique, .userChoice: true
        case .titleMatch: false
        }
    }

    /// The episode number to search for. Episode 0 and fractional numbers are specials: searchable by hand, never auto-picked.
    private static func searchEpisode(for episode: Anime.Episode) -> (number: Int, isSpecial: Bool)? {
        guard let value = episode.episode, value.isFinite, value >= 0 else { return nil }
        let number = Int(value.rounded(.down))
        let isSpecial = number == 0 || value.rounded(.down) != value
        return (number, isSpecial)
    }

    private static func ranked(_ outcome: SubtitleProviderOutcome, languages: [SubtitleLanguage]) -> SubtitleProviderOutcome {
        guard case let .candidates(provider, list) = outcome else { return outcome }
        return .candidates(provider, SubtitleCandidateRanker.limit(list, languages: languages))
    }

    private nonisolated static func foundSubtitle(from payload: SubtitlePayload, episode: Int?) throws -> FoundSubtitle {
        let candidate = payload.candidate
        let outcome = try SubtitlePayloadExtractor.extract(
            payload.bytes,
            fileName: candidate.displayName,
            episode: episode,
            language: candidate.language
        )
        guard case let .subtitle(data, format, memberName) = outcome else {
            throw SubtitlePayloadError.noSubtitleMember
        }
        let text = try SubtitleTextDecoder.decode(data, language: candidate.language)
        // Fail before showing anything when the file holds no usable cues.
        _ = try SubtitleDecoder.decode(text: text, format: format)
        return FoundSubtitle(candidate: candidate, text: text, memberName: memberName)
    }

    private static func languageName(_ language: SubtitleLanguage?) -> String {
        guard let language else {
            return String(localized: "Unknown language", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Name shown for a found subtitle whose language is unknown")
        }
        return Locale.current.localizedString(forLanguageCode: language.code) ?? language.code
    }

    private static func providerName(_ provider: SubtitleProviderID) -> String {
        provider.displayName
    }
}
