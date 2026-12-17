import Foundation

/// Orders provider candidates for display and auto-pick (spec §3.4). Pure and deterministic.
nonisolated enum SubtitleCandidateRanker {
    /// Rows kept per provider before the list is shown.
    static let rowsPerProvider = 50
    /// Slots reserved for each language other than the first requested language.
    static let reservedSlotsPerSecondaryLanguage = 3

    /// Sorts candidates best first. Unusable candidates sort last.
    static func rank(_ candidates: [SubtitleCandidate], languages: [SubtitleLanguage]) -> [SubtitleCandidate] {
        candidates.sorted { lhs, rhs in
            compare(lhs, rhs, languages: languages) == .before
        }
    }

    /// Ranks, then caps each provider to `rowsPerProvider` rows. Up to `reservedSlotsPerSecondaryLanguage`
    /// rows for each non-primary language survive the cap so they are not crowded out.
    static func limit(_ candidates: [SubtitleCandidate], languages: [SubtitleLanguage]) -> [SubtitleCandidate] {
        let ranked = rank(candidates, languages: languages)
        var kept: [SubtitleCandidate] = []
        var countByProvider: [SubtitleProviderID: Int] = [:]
        var reservedByLanguage: [Int: Int] = [:]
        var overflow: [SubtitleCandidate] = []

        for candidate in ranked {
            let used = countByProvider[candidate.provider, default: 0]
            if used < rowsPerProvider {
                kept.append(candidate)
                countByProvider[candidate.provider] = used + 1
            } else {
                overflow.append(candidate)
            }
        }

        for candidate in overflow {
            guard let index = languageIndex(of: candidate, in: languages), index > 0 else { continue }
            let reserved = reservedByLanguage[index, default: 0]
            guard reserved < reservedSlotsPerSecondaryLanguage else { continue }
            reservedByLanguage[index] = reserved + 1
            kept.append(candidate)
        }

        return rank(kept, languages: languages)
    }

    private enum Order {
        case before
        case after
        case tie
    }

    private static func compare(
        _ lhs: SubtitleCandidate,
        _ rhs: SubtitleCandidate,
        languages: [SubtitleLanguage]
    ) -> Order {
        let keys: [(SubtitleCandidate) -> Int] = [
            { isUnusable($0) ? 1 : 0 },
            { languageIndex(of: $0, in: languages) ?? Int.max },
            { $0.languageEvidence == .assumed ? 1 : 0 },
            { episodeRank($0.episode) },
            { formatRank($0.format) },
            { flagRank($0.flags) },
            { sourceRank($0.displayName) }
        ]
        for key in keys {
            let left = key(lhs)
            let right = key(rhs)
            if left != right { return left < right ? .before : .after }
        }
        let leftProvider = providerOrder(lhs.provider)
        let rightProvider = providerOrder(rhs.provider)
        if leftProvider != rightProvider { return leftProvider < rightProvider ? .before : .after }
        if lhs.displayName != rhs.displayName { return lhs.displayName < rhs.displayName ? .before : .after }
        let leftScore = lhs.providerScore ?? -Double.infinity
        let rightScore = rhs.providerScore ?? -Double.infinity
        if leftScore != rightScore { return leftScore > rightScore ? .before : .after }
        return .tie
    }

    /// Unusable candidates sort last: unsupported formats and episodes that name a different episode.
    private static func isUnusable(_ candidate: SubtitleCandidate) -> Bool {
        if case .unsupported = candidate.format { return true }
        return candidate.episode == .mismatch
    }

    private static func languageIndex(of candidate: SubtitleCandidate, in languages: [SubtitleLanguage]) -> Int? {
        guard let language = candidate.language else { return nil }
        return languages.firstIndex { $0.matches(language) }
    }

    private static func episodeRank(_ match: EpisodeMatch) -> Int {
        switch match {
        case .exact: 0
        case .range: 1
        case .unknown: 2
        case .none: 3
        case .mismatch: 4
        }
    }

    /// Raw text beats archives. SRT and VTT rank above ASS/SSA for now.
    private static func formatRank(_ format: SubtitleFormat) -> Int {
        switch format {
        case .srt, .vtt: 0
        case .ass, .ssa: 1
        case .zip, .gzip: 2
        case .unsupported: 3
        }
    }

    /// Plain dialogue first. Hearing-impaired ranks after it; OCR and signs-only come last.
    private static func flagRank(_ flags: SubtitleFlags) -> Int {
        if flags.contains(.ocr) || flags.contains(.signsOnly) { return 3 }
        if flags.contains(.hearingImpaired) { return 1 }
        return 0
    }

    /// Streaming and web sources beat Blu-ray rips; CC tags count as web.
    private static func sourceRank(_ displayName: String) -> Int {
        let tokens = Set(
            displayName
                .uppercased()
                .split { !$0.isLetter && !$0.isNumber }
                .map(String.init)
        )
        if !tokens.isDisjoint(with: ["WEB", "WEBRIP", "WEB-DL", "NF", "NETFLIX", "CR", "CRUNCHYROLL", "AMZN", "AMAZON", "CC"]) {
            return 0
        }
        if tokens.contains("BD") || tokens.contains("BLURAY") || tokens.contains("BDRIP") { return 2 }
        return 1
    }

    private static func providerOrder(_ provider: SubtitleProviderID) -> Int {
        switch provider {
        case .openSubtitlesStremio: 0
        case .opensubtitles: 1
        case .jimaku: 2
        case .subdl: 3
        }
    }
}
