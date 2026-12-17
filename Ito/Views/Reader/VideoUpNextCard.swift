import SwiftUI
import ito_runner

/// Minimal next-episode control shown over the video in the Skip button's place: a "Next Episode" pill whose fill
/// tracks the autoplay countdown, plus a plain "Watch Credits" button during the credits. Presentation only: the view
/// model owns the offer and both actions.
struct VideoUpNextCard: View {
    let offer: UpNextOffer
    let showsWatchCredits: Bool
    let onPlay: () -> Void
    let onWatchCredits: () -> Void

    var body: some View {
        HStack(spacing: 16) {
            if showsWatchCredits {
                Button(action: onWatchCredits) {
                    Text("Watch Credits", comment: "Button that hides the next episode button for this episode and cancels autoplay for it")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.6), radius: 3)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("videoUpNextWatchCredits")
            }
            Button(action: onPlay) {
                playLabel
            }
            .buttonStyle(.plain)
            .accessibilityLabel(playAccessibilityLabel)
            .accessibilityHint(Text(verbatim: Self.episodeLine(offer)))
            .accessibilityIdentifier("videoUpNextPlay")
        }
        .environment(\.colorScheme, .dark)
        // Keep the buttons as their own elements; an identifier on a plain container would replace theirs.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("videoUpNext")
    }

    private var playLabel: some View {
        Label {
            Text("Next Episode", comment: "Button that plays the next episode now")
        } icon: {
            Image(systemName: "play.fill")
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.black)
        .padding(.horizontal, 18)
        .frame(minHeight: 40)
        .background {
            // Fills from left to right as the countdown runs down: empty at 10 seconds, full at 0.
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Color.white.opacity(offer.secondsRemaining == nil ? 0.92 : 0.6)
                    Color.white
                        .frame(width: proxy.size.width * progressFraction)
                }
            }
        }
        .clipShape(Capsule())
        .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
        .frame(minHeight: 44)
        .contentShape(Capsule())
    }

    private var playAccessibilityLabel: Text {
        if let remaining = offer.secondsRemaining {
            return Text(
                "Next Episode in \(remaining)",
                comment: "VoiceOver label of the next episode button while the countdown runs; the number is the seconds remaining"
            )
        }
        return Text("Next Episode", comment: "Button that plays the next episode now")
    }

    private var progressFraction: CGFloat {
        guard let remaining = offer.secondsRemaining else { return 0 }
        return CGFloat(min(max(10 - remaining, 0), 10)) / 10
    }

    /// "Episode 2 · Title", "Episode 2", or the title alone; read by VoiceOver as the button's hint.
    static func episodeLine(_ offer: UpNextOffer) -> String {
        switch (offer.episodeNumber, offer.title) {
        case let (number?, title?):
            return String(localized: "Episode \(number) · \(title)", comment: "VoiceOver hint of the next episode button with the episode number and title; the · separates them")
        case let (number?, nil):
            return String(localized: "Episode \(number)", comment: "VoiceOver hint of the next episode button with only the episode number")
        case let (nil, title?):
            return title
        case (nil, nil):
            return String(localized: "Next episode", comment: "VoiceOver hint of the next episode button when the episode has neither a number nor a title")
        }
    }

    /// VoiceOver text posted once when the card first appears for an episode.
    static func announcement(for offer: UpNextOffer) -> String {
        switch (offer.episodeNumber, offer.title) {
        case let (number?, title?):
            return String(localized: "Up next: Episode \(number) · \(title)", comment: "VoiceOver announcement when the next episode card appears, with episode number and title")
        case let (number?, nil):
            return String(localized: "Up next: Episode \(number)", comment: "VoiceOver announcement when the next episode card appears, with only the episode number")
        case let (nil, title?):
            return String(localized: "Up next: \(title)", comment: "VoiceOver announcement when the next episode card appears, with only the episode title")
        case (nil, nil):
            return String(localized: "Up next", comment: "VoiceOver announcement when the next episode card appears for an episode with no number or title")
        }
    }
}
