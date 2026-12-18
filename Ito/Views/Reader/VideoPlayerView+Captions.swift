import ito_runner
import SwiftUI

/// Rows of the Subtitles menu's checked track picker.
enum SubtitleMenuChoice: Hashable {
    case off
    case source(Int)
    case found(FoundSubtitle)
}

extension VideoPlayerView {
    /// Subtitles menu: the checked track picker, then search, delay and appearance.
    func subtitlesMenu(video: Anime.Video) -> some View {
        Menu {
            Picker(
                selection: subtitleMenuBinding(video: video),
                label: Text("Subtitle Track", comment: "Label for the subtitle track picker inside the Subtitles menu")
            ) {
                Text("Off", comment: "Subtitle track choice that turns subtitles off")
                    .tag(SubtitleMenuChoice.off)
                ForEach(Array((video.subtitles ?? []).enumerated()), id: \.offset) { index, subtitle in
                    Text(sourceSubtitleTitle(subtitle))
                        .tag(SubtitleMenuChoice.source(index))
                }
                if case let .found(found)? = viewModel.selectedSubtitleTrack {
                    Text(foundSubtitleTitle(found))
                        .tag(SubtitleMenuChoice.found(found))
                }
            }
            .pickerStyle(.inline)
            Divider()
            Button(String(localized: "Find Subtitles…", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitles menu item that opens the subtitle search sheet")) {
                subtitleMenuOpen = false
                showSubtitleSearch = true
            }
            Button(String(localized: "Subtitle Delay…", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitles menu item that opens the subtitle delay controls over the player")) {
                subtitleMenuOpen = false
                revealControls()
                showSubtitleDelay = true
            }
            .disabled(!viewModel.subtitleDelayApplies)
            Button(String(localized: "Subtitle Appearance…", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitles menu item that opens the subtitle appearance editor")) {
                subtitleMenuOpen = false
                revealControls()
                showSubtitleAppearance = true
            }
        } label: {
            Label(
                String(localized: "Subtitles", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Player HUD button that opens the Subtitles menu"),
                systemImage: "captions.bubble"
            )
            .labelStyle(.iconOnly)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        // Menu has no open callback on iOS 15; this flag keeps the HUD from auto-hiding while the menu is open.
        .simultaneousGesture(TapGesture().onEnded {
            subtitleMenuOpen = true
            revealControls()
        })
        .accessibilityIdentifier("videoSubtitles")
        .accessibilityValue(subtitleMenuValue)
    }

    private func subtitleMenuBinding(video: Anime.Video) -> Binding<SubtitleMenuChoice> {
        Binding(
            get: { subtitleMenuChoice(video: video) },
            set: { choice in
                subtitleMenuOpen = false
                switch choice {
                case .off:
                    viewModel.selectSubtitle(nil)
                case let .source(index):
                    if let subtitles = video.subtitles, subtitles.indices.contains(index) {
                        viewModel.selectSubtitle(subtitles[index])
                    }
                case .found:
                    break
                }
            }
        )
    }

    private func subtitleMenuChoice(video: Anime.Video) -> SubtitleMenuChoice {
        switch viewModel.selectedSubtitleTrack {
        case let .found(found)?:
            return .found(found)
        case let .source(subtitle)?:
            let token = VideoSubtitleToken(subtitle)
            if let index = video.subtitles?.firstIndex(where: { VideoSubtitleToken($0) == token }) {
                return .source(index)
            }
            return .off
        case nil:
            return .off
        }
    }

    /// Current selection as the Subtitles button's VoiceOver value.
    private var subtitleMenuValue: String {
        switch viewModel.selectedSubtitleTrack {
        case let .found(found)?:
            return foundSubtitleTitle(found)
        case let .source(subtitle)?:
            return subtitle.language
        case nil:
            return String(localized: "Off", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitles button value when no subtitles are shown")
        }
    }

    private func sourceSubtitleTitle(_ subtitle: Anime.Subtitle) -> String {
        subtitle.isHardsub
            ? String(localized: "\(subtitle.language) (Hardsub)", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitle track: language, burned into the video")
            : String(localized: "\(subtitle.language) (Softsub)", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitle track: language, separate track")
    }

    /// Found-track label in the form "language · provider".
    private func foundSubtitleTitle(_ found: FoundSubtitle) -> String {
        let language = found.candidate.language.map { SubtitleLanguagePicker.displayName(for: $0) }
            ?? String(localized: "Unknown language", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Found subtitle track label when the language is not known")
        let provider = SubtitleSearchView.serviceName(for: found.candidate.provider)
        return String(
            localized: "\(language) · \(provider)",
            bundle: AppLocalization.bundle,
            locale: AppLocalization.locale,
            comment: "Found subtitle track label: language name, then the subtitle service name"
        )
    }

    /// Whether the Find Subtitles button fits beside the other top-bar buttons. Only a compact-width portrait bar can
    /// overflow; there the button moves into the Subtitles menu once the row would need more than seven 44-point slots.
    func findSubtitlesFitsTopBar(video: Anime.Video) -> Bool {
        guard horizontalSizeClass == .compact, verticalSizeClass == .regular else { return true }
        var slots = 4 // Close, Playback Settings, Subtitles, Find Subtitles
        if viewModel.episodeCatalog.episodes.count > 1 { slots += 1 }
        if viewModel.pictureInPictureState.isSupported { slots += 1 }
        if (video.audioTracks?.count ?? 0) > 1 { slots += 1 }
        if viewModel.videos.count > 1 { slots += 2 } // The quality label is about two buttons wide.
        return slots <= 7
    }

    /// True when a search has produced subtitles to pick; drives the Find Subtitles badge.
    private var hasFoundSubtitles: Bool {
        if !viewModel.foundSubtitles.isEmpty { return true }
        guard case let .results(outcomes) = viewModel.subtitleSearchState else { return false }
        return outcomes.contains { outcome in
            if case let .candidates(_, list) = outcome { return !list.isEmpty }
            return false
        }
    }

    private var isFoundSubtitleShown: Bool {
        if case .found? = viewModel.selectedSubtitleTrack { return true }
        return false
    }

    /// Activity spinner while searching, or a dot when found subtitles are waiting to be shown.
    @ViewBuilder
    private var subtitleFindBadge: some View {
        if viewModel.isSearchingSubtitles {
            ProgressView()
                .scaleEffect(0.6)
                .frame(width: 44, height: 44)
        } else if hasFoundSubtitles, !isFoundSubtitleShown {
            Circle()
                .fill(Color.accentColor)
                .frame(width: 8, height: 8)
                .frame(width: 44, height: 44, alignment: .topTrailing)
        }
    }

    /// VoiceOver state for the Find Subtitles button; empty when idle.
    private var subtitleFindAccessibilityValue: String {
        if viewModel.isSearchingSubtitles {
            return String(localized: "Searching", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "VoiceOver value for the Find Subtitles button while a search runs")
        }
        if hasFoundSubtitles {
            return String(localized: "Subtitles found", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "VoiceOver value for the Find Subtitles button when subtitles are found")
        }
        return ""
    }

    /// Player HUD button that opens subtitle search; carries the searching and found indicators.
    var findSubtitlesButton: some View {
        Button {
            revealControls()
            showSubtitleSearch = true
        } label: {
            Label(
                String(localized: "Find Subtitles", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Player HUD button that opens the subtitle search sheet"),
                systemImage: "magnifyingglass"
            )
            .labelStyle(.iconOnly)
            .frame(width: 44, height: 44)
            .overlay { subtitleFindBadge }
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("videoFindSubtitles")
        .accessibilityValue(subtitleFindAccessibilityValue)
    }

    private var subtitleDelayBinding: Binding<Double> {
        Binding(
            get: { viewModel.subtitleDelay },
            set: { viewModel.setSubtitleDelay($0) }
        )
    }

    /// Delay controls shown above the transport bar; they stay up while the HUD is held open.
    @ViewBuilder
    var subtitleDelayPanel: some View {
        if showSubtitleDelay {
            SubtitleDelayOverlay(
                delay: subtitleDelayBinding,
                isRemembered: viewModel.subtitleDelayIsRemembered,
                onDone: { showSubtitleDelay = false }
            )
            .padding(.horizontal, 16)
            .padding(.bottom, 96)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
    }

    /// Explains why Picture in Picture is unavailable; removed after a few seconds.
    @ViewBuilder
    var pipSubtitleNotice: some View {
        if pipSubtitleNoticeVisible {
            Text(
                "Picture in Picture isn't available while found subtitles are shown",
                comment: "Short notice shown when Picture in Picture is tapped while found subtitles are displayed, which cannot be drawn in Picture in Picture"
            )
            .font(.callout)
            .multilineTextAlignment(.center)
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.black.opacity(0.8), in: Capsule())
            .padding(.horizontal, 24)
            .padding(.top, 60)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .allowsHitTesting(false)
            .task {
                do {
                    try await Task.sleep(nanoseconds: 3_000_000_000)
                } catch {
                    return
                }
                pipSubtitleNoticeVisible = false
            }
        }
    }
}
