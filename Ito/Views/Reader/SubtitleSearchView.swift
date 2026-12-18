import SwiftUI
import ito_runner

/// Search sheet for found subtitles (spec §4.4). Results are grouped per provider. The view model owns
/// the search, the download phase and the series match; this view presents them and forwards actions.
struct SubtitleSearchView: View {
    @ObservedObject var viewModel: VideoPlayerViewModel

    @Environment(\.presentationMode) private var presentationMode
    @State private var languageFilter: SubtitleLanguage?
    @State private var isShowingMatchPicker = false
    @State private var matchSearchText = ""
    @State private var matchCandidates: [SubtitleMatchCandidateRow] = []
    @State private var matchSearchPhase: SubtitleMatchSearchPhase = .idle
    @State private var seriesSearchTask: Task<Void, Never>?
    @State private var pendingCandidateID: SubtitleCandidateID?
    @State private var setupTarget: SubtitleSetupTarget?

    var body: some View {
        NavigationView {
            List {
                headerSection
                if !availableLanguages.isEmpty {
                    languageSection
                }
                resultSections
            }
            .listStyle(.insetGrouped)
            .navigationTitle(Text("Find Subtitles", comment: "Title of the subtitle search sheet"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        presentationMode.wrappedValue.dismiss()
                    } label: {
                        Text("Cancel", comment: "Button that closes the subtitle search sheet")
                    }
                    .accessibilityIdentifier("subtitleSearch.cancel")
                }
            }
            .onAppear {
                if case .idle = viewModel.subtitleSearchState {
                    viewModel.searchSubtitles()
                }
            }
            .onDisappear {
                seriesSearchTask?.cancel()
                viewModel.cancelSubtitleSearch()
            }
            .onChange(of: viewModel.subtitleDownloadPhase) { phase in
                guard case let .applied(id) = phase, id == pendingCandidateID else { return }
                presentationMode.wrappedValue.dismiss()
            }
            .sheet(isPresented: $isShowingMatchPicker) {
                SubtitleMatchPicker(
                    candidates: matchCandidates,
                    searchText: $matchSearchText,
                    phase: matchSearchPhase,
                    selectedID: viewModel.subtitleSeries.map { String($0.identity.aniListID) },
                    onSelect: chooseMatch,
                    onSearch: runSeriesSearch
                )
            }
            .sheet(item: $setupTarget) { target in
                SubtitleSetupSheet(provider: target.provider)
            }
        }
        .navigationViewStyle(.stack)
    }

    // MARK: - Header

    private var headerSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                if let title = viewModel.subtitleSeriesTitle {
                    Text(verbatim: title)
                        .font(.headline)
                }
                matchCaption
                    .font(.footnote)
                    .foregroundColor(Color(UIColor.secondaryLabel))
                if let episodeNumber {
                    Text("Episode \(episodeNumber)", comment: "Header line showing which episode the subtitle search is for; the number is the episode")
                        .font(.footnote)
                        .foregroundColor(Color(UIColor.secondaryLabel))
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("subtitleSearch.series")

            Button {
                openMatchPicker()
            } label: {
                Text("Change", comment: "Button that changes the series used for subtitle search")
                    .frame(minHeight: 44)
            }
            .accessibilityIdentifier("subtitleSearch.changeMatch")
        }
    }

    private var matchCaption: Text {
        guard let series = viewModel.subtitleSeries else {
            return Text(
                "Not matched — results found by title",
                comment: "Caption under the series name when no series was identified and results come from a title search"
            )
        }
        switch series.evidence {
        case .trackerLink:
            return Text("Matched from your AniList link", comment: "Caption under the series name when it came from the AniList link")
        case .titleMatch:
            return Text("Matched by title", comment: "Caption under the series name when it was matched by title search")
        case .userChoice:
            return Text("Series you picked", comment: "Caption under the series name when the user picked the series")
        default:
            return Text("Matched automatically", comment: "Caption under the series name when it was matched automatically by an identifier")
        }
    }

    private var episodeNumber: Int? {
        guard let value = viewModel.episode.episode, value.isFinite, value >= 0 else { return nil }
        return Int(value.rounded(.down))
    }

    // MARK: - Language filter

    private var languageSection: some View {
        Section {
            Menu {
                Button {
                    languageFilter = nil
                } label: {
                    Text("All Languages", comment: "Language filter option that shows every language")
                }
                ForEach(availableLanguages, id: \.self) { language in
                    Button {
                        languageFilter = language
                    } label: {
                        Text(verbatim: SubtitleLanguagePicker.displayName(for: language))
                    }
                }
            } label: {
                HStack {
                    Text("Language", comment: "Label for the subtitle language filter")
                        .foregroundColor(Color(UIColor.label))
                    Spacer()
                    Text(verbatim: languageFilterTitle)
                        .foregroundColor(Color(UIColor.secondaryLabel))
                    Image(systemName: "chevron.up.chevron.down")
                        .foregroundColor(Color(UIColor.secondaryLabel))
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 44)
            }
            .accessibilityIdentifier("subtitleSearch.languageFilter")
        }
    }

    private var languageFilterTitle: String {
        guard let languageFilter else {
            return String(localized: "All Languages", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Language filter option that shows every language")
        }
        return SubtitleLanguagePicker.displayName(for: languageFilter)
    }

    private var availableLanguages: [SubtitleLanguage] {
        guard case let .results(outcomes) = viewModel.subtitleSearchState else { return [] }
        var seen: Set<SubtitleLanguage> = []
        var languages: [SubtitleLanguage] = []
        for outcome in outcomes {
            guard case let .candidates(_, candidates) = outcome else { continue }
            for candidate in candidates {
                if let language = candidate.language, seen.insert(language).inserted {
                    languages.append(language)
                }
            }
        }
        return languages.sorted {
            SubtitleLanguagePicker.displayName(for: $0) < SubtitleLanguagePicker.displayName(for: $1)
        }
    }

    // MARK: - Results

    @ViewBuilder
    private var resultSections: some View {
        switch viewModel.subtitleSearchState {
        case .idle:
            Section {
                Button {
                    viewModel.searchSubtitles()
                } label: {
                    Text("Search Subtitles", comment: "Button that starts the subtitle search")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .accessibilityIdentifier("subtitleSearch.start")
            }
        case .searching:
            Section {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Searching…", comment: "Status while subtitle providers are being searched")
                }
                .frame(minHeight: 44)
            }
        case let .results(outcomes):
            ForEach(outcomes, id: \.provider) { outcome in
                providerSection(outcome)
            }
            if !outcomes.isEmpty, outcomes.allSatisfy(isOffline) {
                Section {
                    Text("You're offline. Downloaded subtitles are still available.", comment: "Message when the device has no network during subtitle search")
                }
            }
        case .needsMatch:
            Section {
                Text(
                    "Choose which series this is to search for subtitles.",
                    comment: "Shown when the series for subtitle search could not be identified automatically"
                )
                Button {
                    openMatchPicker()
                } label: {
                    Text("Choose Series", comment: "Button that opens the series picker for subtitle search")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .accessibilityIdentifier("subtitleSearch.chooseSeries")
            }
        case .failed:
            Section {
                Text("Couldn't search subtitles.", comment: "Error when the subtitle search fails as a whole")
                Button {
                    viewModel.searchSubtitles()
                } label: {
                    Text("Try Again", comment: "Button that repeats a failed subtitle search")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .accessibilityIdentifier("subtitleSearch.retry")
            }
        }
    }

    @ViewBuilder
    private func providerSection(_ outcome: SubtitleProviderOutcome) -> some View {
        switch outcome {
        case let .candidates(provider, candidates):
            let visible = candidates.filter(isVisible)
            Section {
                if visible.isEmpty {
                    Text("No subtitles found", comment: "Empty state for one provider in subtitle search")
                        .foregroundColor(Color(UIColor.secondaryLabel))
                }
                ForEach(visible, id: \.id) { candidate in
                    resultRow(candidate)
                }
            } header: {
                Text(verbatim: Self.serviceName(for: provider))
            }
        case let .failed(provider, error):
            Section {
                errorMessage(error)
                    .foregroundColor(Color(UIColor.secondaryLabel))
                if case .unauthorized = error, let target = SubtitleSetupTarget(provider: provider) {
                    setupButton(target)
                }
                Button {
                    viewModel.searchSubtitles()
                } label: {
                    Text("Try Another", comment: "Button that searches again after one provider failed")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .accessibilityIdentifier("subtitleSearch.retry.\(provider.rawValue)")
            } header: {
                Text(verbatim: Self.serviceName(for: provider))
            }
        case let .skipped(provider, reason):
            Section {
                skipMessage(reason)
                    .foregroundColor(Color(UIColor.secondaryLabel))
                if reason == .needsKey || reason == .notConfigured, let target = SubtitleSetupTarget(provider: provider) {
                    setupButton(target)
                }
            } header: {
                Text(verbatim: Self.serviceName(for: provider))
            }
        }
    }

    private func resultRow(_ candidate: SubtitleCandidate) -> some View {
        Button {
            select(candidate)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: candidate.displayName)
                    .foregroundColor(Color(UIColor.label))
                    .lineLimit(2)
                HStack(spacing: 8) {
                    if let language = candidate.language {
                        Text(verbatim: SubtitleLanguagePicker.displayName(for: language))
                    }
                    if let badge = Self.formatBadge(candidate.format) {
                        Text(verbatim: badge)
                            .font(.caption)
                            .bold()
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary))
                    }
                }
                .font(.footnote)
                .foregroundColor(Color(UIColor.secondaryLabel))
                flagLabels(candidate.flags)
                Text(verbatim: Self.serviceName(for: candidate.provider))
                    .font(.caption)
                    .foregroundColor(Color(UIColor.secondaryLabel))
                if isDownloading(candidate) {
                    ProgressView()
                        .accessibilityLabel(Text("Downloading subtitle", comment: "Accessibility label for the spinner while one subtitle downloads"))
                }
                if let failure = downloadFailure(for: candidate) {
                    downloadFailureText(failure)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        }
        .disabled(isDownloadInProgress)
        .accessibilityIdentifier("subtitleSearch.result")
    }

    @ViewBuilder
    private func flagLabels(_ flags: SubtitleFlags) -> some View {
        if !flags.isEmpty {
            HStack(spacing: 8) {
                if flags.contains(.hearingImpaired) {
                    Text("Hearing impaired", comment: "Subtitle flag: written for people who are deaf or hard of hearing")
                }
                if flags.contains(.forced) {
                    Text("Forced", comment: "Subtitle flag: only translates foreign-language dialogue")
                }
                if flags.contains(.signsOnly) {
                    Text("Signs only", comment: "Subtitle flag: covers on-screen signs and text only")
                }
                if flags.contains(.dualLanguage) {
                    Text("Dual language", comment: "Subtitle flag: shows two languages at once")
                }
                if flags.contains(.ocr) {
                    Text(verbatim: "OCR")
                }
            }
            .font(.caption)
            .foregroundColor(Color(UIColor.secondaryLabel))
        }
    }

    private func setupButton(_ target: SubtitleSetupTarget) -> some View {
        Button {
            setupTarget = target
        } label: {
            Text("Set Up…", comment: "Button that opens the key or sign-in setup for one subtitle provider")
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .accessibilityIdentifier("subtitleSearch.setup.\(target.provider.rawValue)")
    }

    // MARK: - Messages

    private func errorMessage(_ error: SubtitleProviderError) -> Text {
        switch error {
        case .unauthorized:
            return Text("The saved key was rejected. Update it to search this provider.", comment: "Provider error: the saved API key is no longer accepted")
        case .rateLimited:
            return Text("Rate limited. Try again later.", comment: "Provider error: too many requests from this device")
        case .quotaExceeded:
            return Text("Today's download limit is used up.", comment: "Provider error: the daily download quota is spent")
        case let .network(code) where code == .notConnectedToInternet:
            return Text("You're offline. Downloaded subtitles are still available.", comment: "Message when the device has no network during subtitle search")
        case .network:
            return Text("Couldn't reach this provider.", comment: "Provider error: the network request failed")
        case .transportRefused:
            return Text("Blocked by the app's network settings.", comment: "Provider error: the app's network policy refused the request")
        case .notFound:
            return Text("No subtitles found", comment: "Empty state for one provider in subtitle search")
        default:
            return Text("This provider returned something the app couldn't use.", comment: "Provider error: the response could not be read")
        }
    }

    private func skipMessage(_ reason: SubtitleSkipReason) -> Text {
        switch reason {
        case .needsKey:
            return Text("Add a key to search this provider.", comment: "Skipped provider: no API key is saved")
        case .notConfigured:
            return Text("This provider isn't set up.", comment: "Skipped provider: the provider is not configured")
        case .needsSeries:
            return Text("Choose the series to search this provider.", comment: "Skipped provider: it needs the series to be identified first")
        case .timedOut:
            return Text("This provider took too long to respond.", comment: "Skipped provider: the search timed out")
        }
    }

    private func downloadFailureText(_ failure: SubtitleDownloadFailure) -> Text {
        switch failure {
        case .quotaExceeded:
            return Text("Today's download limit is used up. Try another result.", comment: "Download failure: the provider's daily download limit is spent; the user should pick another result")
        case .rateLimited:
            return Text("Too many requests. Try another result or wait a moment.", comment: "Download failure: the provider is rate limiting requests")
        case .notSignedIn:
            return Text("Sign in to this provider to download.", comment: "Download failure: the provider requires a signed-in account")
        case .network:
            return Text("Couldn't reach this provider.", comment: "Provider error: the network request failed")
        case .unreadable:
            return Text("This subtitle couldn't be read. Try another result.", comment: "Download failure: the downloaded subtitle file could not be read")
        }
    }

    // MARK: - Actions

    private func isVisible(_ candidate: SubtitleCandidate) -> Bool {
        guard let languageFilter else { return true }
        guard let language = candidate.language else { return false }
        return language.matches(languageFilter)
    }

    private func isOffline(_ outcome: SubtitleProviderOutcome) -> Bool {
        guard case let .failed(_, .network(code)) = outcome else { return false }
        return code == .notConnectedToInternet
    }

    private var isDownloadInProgress: Bool {
        if case .downloading = viewModel.subtitleDownloadPhase { return true }
        return false
    }

    private func isDownloading(_ candidate: SubtitleCandidate) -> Bool {
        guard case let .downloading(id) = viewModel.subtitleDownloadPhase else { return false }
        return id == candidate.id
    }

    private func downloadFailure(for candidate: SubtitleCandidate) -> SubtitleDownloadFailure? {
        guard case let .failed(id, failure) = viewModel.subtitleDownloadPhase, id == candidate.id else { return nil }
        return failure
    }

    private func select(_ candidate: SubtitleCandidate) {
        pendingCandidateID = candidate.id
        viewModel.selectFoundSubtitle(candidate)
    }

    private func openMatchPicker() {
        matchSearchText = viewModel.subtitleSeriesTitle ?? ""
        isShowingMatchPicker = true
        runSeriesSearch()
    }

    private func chooseMatch(_ id: String) {
        guard let aniListID = Int(id) else { return }
        viewModel.changeMatch(to: aniListID)
        isShowingMatchPicker = false
    }

    private func runSeriesSearch() {
        let query = matchSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        seriesSearchTask?.cancel()
        matchCandidates = []
        guard !query.isEmpty else {
            matchSearchPhase = .idle
            return
        }
        matchSearchPhase = .searching
        seriesSearchTask = Task { @MainActor in
            do {
                let series = try await viewModel.searchSeriesCandidates(title: query)
                guard !Task.isCancelled else { return }
                matchCandidates = series.map(Self.matchRow)
                matchSearchPhase = series.isEmpty ? .noResults : .results
            } catch {
                guard !Task.isCancelled else { return }
                matchSearchPhase = .failed
            }
        }
    }

    // MARK: - Static helpers

    private static func matchRow(_ series: AniListSeriesCandidate) -> SubtitleMatchCandidateRow {
        SubtitleMatchCandidateRow(
            id: String(series.aniListID),
            title: series.title,
            alternateTitle: alternateTitle(for: series),
            year: series.year,
            format: series.format,
            episodeCount: series.episodeCount,
            coverURL: series.coverURL
        )
    }

    /// The romaji or English title that differs from the displayed one, if any.
    private static func alternateTitle(for series: AniListSeriesCandidate) -> String? {
        [series.romajiTitle, series.englishTitle]
            .compactMap { $0 }
            .first(where: { $0 != series.title })
    }

    /// Service names are proper nouns, so they stay untranslated.
    static func serviceName(for provider: SubtitleProviderID) -> String {
        provider.displayName
    }

    private static func formatBadge(_ format: SubtitleFormat) -> String? {
        switch format {
        case .srt: return "SRT"
        case .ass: return "ASS"
        case .ssa: return "SSA"
        case .vtt: return "VTT"
        case .zip, .gzip, .unsupported: return nil
        }
    }
}

/// A provider whose key or sign-in can be set up from the search sheet. Stremio's OpenSubtitles add-on is keyless.
private struct SubtitleSetupTarget: Identifiable {
    let provider: SubtitleProviderID

    var id: SubtitleProviderID { provider }

    init?(provider: SubtitleProviderID) {
        guard provider != .openSubtitlesStremio else { return nil }
        self.provider = provider
    }
}

/// Key entry or OpenSubtitles sign-in, presented from the search sheet over the same Keychain-backed store Player settings uses.
private struct SubtitleSetupSheet: View {
    let provider: SubtitleProviderID
    private let credentials: SubtitleCredentialStore
    private let openSubtitlesVerifier: OpenSubtitlesSession

    @Environment(\.presentationMode) private var presentationMode

    init(provider: SubtitleProviderID) {
        self.provider = provider
        let credentials = SubtitleCredentialStore()
        self.credentials = credentials
        openSubtitlesVerifier = OpenSubtitlesSession(credentials: credentials) { request, limit in
            try await PolicyHTTPTransport().boundedData(for: request, limit: limit)
        }
    }

    var body: some View {
        NavigationView {
            content
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button {
                            presentationMode.wrappedValue.dismiss()
                        } label: {
                            Text("Done", comment: "Button that closes the subtitle provider setup sheet")
                        }
                    }
                }
        }
        .navigationViewStyle(.stack)
    }

    @ViewBuilder
    private var content: some View {
        switch provider {
        case .opensubtitles:
            OpenSubtitlesAccountView(credentials: credentials, verifier: openSubtitlesVerifier)
        default:
            SubtitleProviderAccountView(provider: provider, keys: credentials)
        }
    }
}
