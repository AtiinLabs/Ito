import Foundation

/// Decides whether the finder may select a found subtitle without the person choosing it (spec §4.5).
/// Auto-pick never interrupts playback or raises alerts; the caller applies the result.
nonisolated enum SubtitleAutoPickPolicy {
    /// The first requested language is primary. Auto-pick only trusts a language tag it can verify,
    /// or Japanese when Japanese is the first language.
    static func pick(
        mode: SubtitleAutoFindModePreference,
        sourceHasSubtitles: Bool,
        seriesIsTrusted: Bool,
        candidates: [SubtitleCandidate],
        languages: [SubtitleLanguage],
        isPictureInPicture: Bool
    ) -> SubtitleCandidate? {
        guard !isPictureInPicture, seriesIsTrusted else { return nil }
        switch mode {
        case .off:
            return nil
        case .whenSourceHasNone:
            guard !sourceHasSubtitles else { return nil }
        case .always:
            break
        }
        guard let primary = languages.first else { return nil }
        let ranked = SubtitleCandidateRanker.rank(candidates, languages: languages)
        guard let top = ranked.first,
              top.episode == .exact,
              top.format.isTextSubtitle,
              let language = top.language,
              primary.matches(language)
        else { return nil }
        switch top.languageEvidence {
        case .provider, .fileName:
            return top
        case .assumed:
            return primary == .japanese ? top : nil
        }
    }
}
