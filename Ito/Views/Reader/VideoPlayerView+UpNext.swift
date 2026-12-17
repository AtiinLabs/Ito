import SwiftUI
import ito_runner
import UIKit

extension VideoPlayerView {
    /// Up Next takes the place of Skip Outro while the card is offered. Skip Intro is unaffected.
    func upNextReplacesSkip(_ segment: AniSkipSegment) -> Bool {
        segment.kind == .outro && viewModel.upNextOffer != nil
    }

    /// Bottom-right next episode card. Hidden while the screen is locked or the scrubber is held, like the skip button.
    var upNextOverlay: some View {
        let visibleOffer = screenLocked || scrubPosition != nil ? nil : viewModel.upNextOffer
        return VStack {
            Spacer()
            HStack {
                Spacer()
                if let offer = visibleOffer {
                    VideoUpNextCard(
                        offer: offer,
                        showsWatchCredits: offer.duringCredits || viewModel.transport.status != .ended,
                        onPlay: { viewModel.playUpNext() },
                        onWatchCredits: { viewModel.watchCredits() }
                    )
                    .transition(reduceMotion ? AnyTransition.opacity : .move(edge: .trailing).combined(with: .opacity))
                }
            }
            .padding(.trailing, 16)
            .padding(.bottom, skipButtonBottomPadding)
        }
        // Animates only appearance and removal, so countdown ticks do not animate the card.
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: visibleOffer != nil)
        .onAppear { announceUpNext(visibleOffer) }
        .onChange(of: visibleOffer) { announceUpNext($0) }
    }

    /// Announces the card once per next episode, so a countdown tick or a re-show does not repeat it.
    func announceUpNext(_ offer: UpNextOffer?) {
        guard voiceOverEnabled, let offer, upNextAnnouncedEpisode != offer.episodeIndex else { return }
        upNextAnnouncedEpisode = offer.episodeIndex
        UIAccessibility.post(notification: .announcement, argument: VideoUpNextCard.announcement(for: offer))
    }
}
