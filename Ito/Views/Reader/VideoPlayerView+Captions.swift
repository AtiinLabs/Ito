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
}
