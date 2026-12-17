import Foundation
import ito_runner

/// The next-episode card shown near the end of playback.
struct UpNextOffer: Equatable {
    let episodeIndex: Int
    /// The next episode's number without a trailing ".0".
    let episodeNumber: String?
    /// The next episode's title, omitted when it only repeats the episode number.
    let title: String?
    /// Whole seconds until autoplay; set only while autoplay is on and the countdown runs.
    let secondsRemaining: Int?
    let duringCredits: Bool
}

private enum UpNextTiming {
    /// How close to the end the card appears when no ending segment is known: 5% of the episode, at most 30 seconds,
    /// so short clips are not covered by the card for most of their length.
    static func revealWindow(duration: Double) -> Double { min(30, duration * 0.05) }
    /// How close to the end the autoplay countdown starts; never before the card itself appears.
    static func countdownWindow(duration: Double) -> Double { min(10, revealWindow(duration: duration)) }
}

extension VideoPlayerViewModel {
    var upNextOffer: UpNextOffer? {
        guard isActive, loadPhase == .content, !pictureInPictureState.isActive,
              !upNextWatchCreditsDismissed,
              let nextIndex = nextEpisodeIndex,
              episodeCatalog.episodes.indices.contains(nextIndex),
              let duration = transport.duration, duration.isFinite, duration > 0 else { return nil }
        let next = episodeCatalog.episodes[nextIndex]
        guard !next.isPaywalled else { return nil }

        let ended = transport.status == .ended
        let duringCredits = activeSkipSegment?.kind == .outro
        let remaining = max(0, duration - transport.position)
        guard ended || duringCredits || remaining <= UpNextTiming.revealWindow(duration: duration) else { return nil }

        let countdown: Int?
        if dependencies.autoplayNextEpisode(), ended {
            countdown = 0
        } else if dependencies.autoplayNextEpisode(), remaining <= UpNextTiming.countdownWindow(duration: duration) {
            countdown = Int(ceil(remaining))
        } else {
            countdown = nil
        }

        let numberText = upNextEpisodeNumber(next.episode)
        return UpNextOffer(
            episodeIndex: nextIndex,
            episodeNumber: numberText,
            title: upNextTitle(for: next, numberText: numberText),
            secondsRemaining: countdown,
            duringCredits: duringCredits
        )
    }

    /// The Next Episode action.
    func playUpNext() {
        guard let nextIndex = nextEpisodeIndex else { return }
        selectEpisode(at: nextIndex)
    }

    /// The Watch Credits action: hides the card and cancels autoplay for the current episode.
    func watchCredits() {
        guard isActive else { return }
        upNextWatchCreditsDismissed = true
    }

    /// Advances when playback ends with autoplay on and the card has not been dismissed. The switch happens on the
    /// next main-actor turn, outside the transport callback that is still reporting from the old player, and only if
    /// the same episode is still the one that ended.
    func handleUpNextTransport(previous: VideoTransportState, current: VideoTransportState) {
        guard previous.status != .ended, current.status == .ended,
              presentationAttached, dependencies.autoplayNextEpisode(),
              upNextOffer != nil else { return }
        let endedEpisodeKey = episode.key
        Task { @MainActor [weak self] in
            guard let self, self.episode.key == endedEpisodeKey, self.transport.status == .ended,
                  self.presentationAttached, self.upNextOffer != nil else { return }
            self.playUpNext()
        }
    }

    private func upNextEpisodeNumber(_ number: Float32?) -> String? {
        guard let number, number.isFinite else { return nil }
        if let whole = Int(exactly: number) { return String(whole) }
        return String(number)
    }

    /// The source's title, unless it only repeats the number (for example "Episode 2" or "EP 2").
    private func upNextTitle(for episode: Anime.Episode, numberText: String?) -> String? {
        guard let title = episode.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
            return nil
        }
        if let numberText {
            let plain = title.lowercased().filter { !$0.isWhitespace && $0 != "." }
            let digits = numberText.filter { $0 != "." }
            if ["episode\(digits)", "ep\(digits)", digits].contains(plain) { return nil }
        }
        return title
    }
}
