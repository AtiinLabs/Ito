import ito_runner

/// Keeps duplicate catalog rows distinct and never infers an episode number from a title.
nonisolated struct VideoEpisodeCatalog {
    let episodes: [Anime.Episode]

    func index(of selection: Anime.Episode) -> Int? {
        episodes.firstIndex { episode in
            episode.key.utf8.elementsEqual(selection.key.utf8)
                && episode.lang == selection.lang
                && episode.url == selection.url
                && episode.episode == selection.episode
                && episode.title == selection.title
                && episode.dateUpdated == selection.dateUpdated
                && (episode.paywalled ?? false) == (selection.paywalled ?? false)
        }
    }

    /// Suggest only the next numbered episode in the same language. An ambiguous or locked
    /// target stays explicit in the chooser; never skip over it to a different episode.
    func next(after index: Int?) -> Int? {
        guard let index, episodes.indices.contains(index),
              let current = episodes[index].episode, current.isFinite, current >= 0 else { return nil }
        let language = episodes[index].lang
        var candidate: Int?
        var number: Float = .infinity
        var ambiguous = false
        for (offset, episode) in episodes.enumerated() {
            guard episode.lang == language, let value = episode.episode, value.isFinite, value > current else { continue }
            if value < number {
                candidate = offset
                number = value
                ambiguous = false
            } else if value == number {
                ambiguous = true
            }
        }
        guard let candidate, !ambiguous, episodes[candidate].paywalled != true else { return nil }
        return candidate
    }
}
