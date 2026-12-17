import ito_runner
import SwiftUI

/// Sheets opened from the "Select Subtitles" dialog. They are presented only after the dialog closes.
enum VideoSubtitleSheet: Identifiable {
    case search
    case delay

    var id: Self { self }
}

extension VideoPlayerView {
    /// Found-track entries, search, and delay, placed between the source tracks and Appearance.
    @ViewBuilder
    var subtitleFindingButtons: some View {
        ForEach(Array(viewModel.foundSubtitles.enumerated()), id: \.offset) { _, found in
            Button(foundSubtitleTitle(found)) {
                viewModel.selectFoundSubtitle(found)
            }
        }
        Button(
            viewModel.hasConfiguredSubtitleProvider
                ? String(localized: "Search Subtitles…", comment: "Subtitle menu item that opens the subtitle search sheet")
                : String(localized: "Set Up Subtitle Search…", comment: "Subtitle menu item shown when no subtitle provider key is set; opens the search sheet, which explains setup")
        ) {
            pendingSubtitleSheet = .search
        }
        Button(String(localized: "Subtitle Delay…", comment: "Subtitle menu item that opens the subtitle delay sheet")) {
            pendingSubtitleSheet = .delay
        }
        .disabled(viewModel.selectedSubtitleTrack == nil)
    }

    @ViewBuilder
    func subtitleSheetContent(_ sheet: VideoSubtitleSheet) -> some View {
        switch sheet {
        case .search:
            SubtitleSearchView(
                viewModel: viewModel,
                seriesTitle: viewModel.subtitleSeriesTitle ?? "",
                matchSource: viewModel.subtitleMatchedByTitle ? .title : .anilistLink
            )
        case .delay:
            SubtitleDelaySheet(
                delay: Binding(
                    get: { viewModel.subtitleDelay },
                    set: { viewModel.setSubtitleDelay($0) }
                ),
                trackTitle: selectedSubtitleTrackTitle,
                onDone: { subtitleSheet = nil }
            )
        }
    }

    /// Opens a sheet requested from the dialog once the dialog has closed.
    func presentPendingSubtitleSheet() {
        guard !showSubtitleSelector, let pending = pendingSubtitleSheet else { return }
        pendingSubtitleSheet = nil
        subtitleSheet = pending
    }

    private var selectedSubtitleTrackTitle: String {
        switch viewModel.selectedSubtitleTrack {
        case let .source(subtitle)?:
            return subtitle.language
        case let .found(found)?:
            return foundSubtitleTitle(found)
        case nil:
            return ""
        }
    }

    /// Found-track label in the form "language · provider".
    private func foundSubtitleTitle(_ found: FoundSubtitle) -> String {
        let language = found.candidate.language.map { SubtitleLanguagePicker.displayName(for: $0) }
            ?? String(localized: "Unknown language", comment: "Found subtitle track label when the language is not known")
        let provider = SubtitleSearchView.serviceName(for: found.candidate.provider)
        return String(
            localized: "\(language) · \(provider)",
            comment: "Found subtitle track label: language name, then the subtitle service name"
        )
    }

    /// True while a subtitle search is running; drives the Find Subtitles button's activity indicator.
    var isSearchingSubtitles: Bool {
        if case .searching = viewModel.subtitleSearchState { return true }
        return false
    }

    /// True when a search has produced subtitles to pick; drives the Find Subtitles button's found indicator.
    var hasFoundSubtitles: Bool {
        if !viewModel.foundSubtitles.isEmpty { return true }
        guard case let .results(outcomes) = viewModel.subtitleSearchState else { return false }
        return outcomes.contains { outcome in
            if case let .candidates(_, list) = outcome { return !list.isEmpty }
            return false
        }
    }

    /// Activity or found indicator drawn over the Find Subtitles icon; nothing when idle.
    @ViewBuilder
    var subtitleFindBadge: some View {
        if isSearchingSubtitles {
            ProgressView()
                .scaleEffect(0.6)
                .frame(width: 44, height: 44)
        } else if hasFoundSubtitles {
            Circle()
                .fill(Color.accentColor)
                .frame(width: 8, height: 8)
                .frame(width: 44, height: 44, alignment: .topTrailing)
        }
    }

    /// VoiceOver state for the Find Subtitles button; empty when idle.
    var subtitleFindAccessibilityValue: String {
        if isSearchingSubtitles {
            return String(localized: "Searching", comment: "VoiceOver value for the Find Subtitles button while a search runs")
        }
        if hasFoundSubtitles {
            return String(localized: "Subtitles found", comment: "VoiceOver value for the Find Subtitles button when subtitles are found")
        }
        return ""
    }

    /// Player HUD button that opens subtitle search; carries the searching and found indicators.
    var findSubtitlesButton: some View {
        Button {
            revealControls()
            subtitleSheet = .search
        } label: {
            Label(
                String(localized: "Find Subtitles", comment: "Player HUD button that opens the subtitle search sheet"),
                systemImage: "text.magnifyingglass"
            )
            .labelStyle(.iconOnly)
            .frame(width: 44, height: 44)
            .overlay { subtitleFindBadge }
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("videoFindSubtitles")
        .accessibilityValue(subtitleFindAccessibilityValue)
    }
}
