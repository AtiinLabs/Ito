import SwiftUI

/// How the series for a subtitle search was chosen. Shown as the header caption.
enum SubtitleSearchMatchSource: Equatable, Sendable {
    case anilistLink
    case title
}

/// Search sheet for found subtitles (spec §4.4). Results are grouped per provider. The host passes
/// the series lookup; the view model owns the search, selection and series-match work.
struct SubtitleSearchView: View {
    @ObservedObject var viewModel: VideoPlayerViewModel
    let seriesTitle: String
    let matchSource: SubtitleSearchMatchSource

    @Environment(\.presentationMode) private var presentationMode
    @State private var languageFilter: SubtitleLanguage?
    @State private var isShowingMatchPicker = false
    @State private var matchSearchText = ""
    @State private var matchCandidates: [SubtitleMatchCandidateRow] = []
    @State private var matchSearchFailed = false
    @State private var seriesSearchTask: Task<Void, Never>?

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
            .sheet(isPresented: $isShowingMatchPicker) {
                SubtitleMatchPicker(
                    candidates: matchCandidates,
                    searchText: $matchSearchText,
                    selectedID: nil,
                    onSelect: chooseMatch,
                    onSearch: runSeriesSearch
                )
            }
            .alert(
                Text("Couldn't search series", comment: "Alert title when the series search for subtitle matching fails"),
                isPresented: $matchSearchFailed
            ) {
                Button("OK", role: .cancel) {}
            }
        }
        .navigationViewStyle(.stack)
    }

    // MARK: - Header

    private var headerSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: seriesTitle)
                    .font(.headline)
                matchCaption
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("subtitleSearch.series")

            Button {
                isShowingMatchPicker = true
            } label: {
                Text("Change", comment: "Button that changes the series used for subtitle search")
                    .frame(minHeight: 44)
            }
            .accessibilityIdentifier("subtitleSearch.changeMatch")
        }
    }

    @ViewBuilder
    private var matchCaption: some View {
        switch matchSource {
        case .anilistLink:
            Text("Matched from your AniList link", comment: "Caption under the series name when it came from the AniList link")
        case .title:
            Text("Matched by title", comment: "Caption under the series name when it was matched by title search")
        }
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
                    Spacer()
                    Text(verbatim: languageFilterTitle)
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.up.chevron.down")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 44)
            }
            .accessibilityIdentifier("subtitleSearch.languageFilter")
        }
    }

    private var languageFilterTitle: String {
        guard let languageFilter else {
            return String(localized: "All Languages", comment: "Language filter option that shows every language")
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
                    isShowingMatchPicker = true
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
                        .foregroundStyle(.secondary)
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
                    .foregroundStyle(.secondary)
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
                    .foregroundStyle(.secondary)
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
                    .foregroundStyle(.primary)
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
                .foregroundStyle(.secondary)
                flagLabels(candidate.flags)
                Text(verbatim: Self.serviceName(for: candidate.provider))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        }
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
            .foregroundStyle(.secondary)
        }
    }

    // MARK: - Messages

    private func errorMessage(_ error: SubtitleProviderError) -> Text {
        switch error {
        case .unauthorized:
            return Text("The saved key was rejected. Check it in Player settings.", comment: "Provider error: the saved API key is no longer accepted")
        case let .rateLimited(until):
            let seconds = max(0, Int(until.timeIntervalSinceNow.rounded(.up)))
            return Text("Rate limited. Try again in \(seconds) s.", comment: "Provider error: too many requests; the number is seconds to wait")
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
            return Text("Add a key in Player settings to search this provider.", comment: "Skipped provider: no API key is saved")
        case .notConfigured:
            return Text("This provider isn't set up.", comment: "Skipped provider: the provider is not configured")
        case .needsSeries:
            return Text("Choose the series to search this provider.", comment: "Skipped provider: it needs the series to be identified first")
        case .timedOut:
            return Text("This provider took too long to respond.", comment: "Skipped provider: the search timed out")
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

    private func select(_ candidate: SubtitleCandidate) {
        viewModel.selectFoundSubtitle(candidate)
        presentationMode.wrappedValue.dismiss()
    }

    private func chooseMatch(_ id: String) {
        guard let aniListID = Int(id) else { return }
        viewModel.changeMatch(to: aniListID)
        isShowingMatchPicker = false
    }

    private func runSeriesSearch() {
        let query = matchSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        seriesSearchTask?.cancel()
        guard !query.isEmpty else {
            matchCandidates = []
            return
        }
        seriesSearchTask = Task { @MainActor in
            do {
                let series = try await viewModel.searchSeriesCandidates(title: query)
                guard !Task.isCancelled else { return }
                matchCandidates = series.map(Self.matchRow)
            } catch {
                guard !Task.isCancelled else { return }
                matchCandidates = []
                matchSearchFailed = true
            }
        }
    }

    // MARK: - Static helpers

    private static func matchRow(_ series: AniListSeriesCandidate) -> SubtitleMatchCandidateRow {
        SubtitleMatchCandidateRow(
            id: String(series.aniListID),
            title: series.title,
            subtitle: "AniList",
            year: nil,
            format: nil,
            episodeCount: nil
        )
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
