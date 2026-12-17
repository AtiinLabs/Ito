import SwiftUI
import ito_runner

/// Minimal next-episode control shown over the video in the Skip button's place: a "Next Episode" pill whose fill
/// tracks the autoplay countdown, with a small close button. Closing it, or swiping it right, hides it and cancels
/// autoplay for this episode. Presentation only: the view model owns the offer and both actions.
struct VideoUpNextCard: View {
    let offer: UpNextOffer
    let onPlay: () -> Void
    let onDismiss: () -> Void

    @State private var dragOffset: CGFloat = 0
    private static let swipeDismissDistance: CGFloat = 60

    var body: some View {
        HStack(spacing: 4) {
            // A tap gesture rather than a Button: a Button still fires when a swipe lifts over it, which would start
            // the next episode instead of dismissing.
            playLabel
                .onTapGesture(perform: onPlay)
                .accessibilityElement(children: .ignore)
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(playAccessibilityLabel)
                .accessibilityHint(Text(verbatim: Self.episodeLine(offer)))
                .accessibilityAction(.default, onPlay)
                .accessibilityIdentifier("videoUpNextPlay")
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(.black.opacity(0.6), in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Hide Next Episode", comment: "VoiceOver label of the small close button beside the next episode button; hiding it also cancels autoplay for this episode"))
            .accessibilityIdentifier("videoUpNextDismiss")
        }
        .offset(x: dragOffset)
        .opacity(1 - min(dragOffset / (Self.swipeDismissDistance * 2), 0.6))
        .gesture(
            DragGesture(minimumDistance: 12)
                .onChanged { dragOffset = max(0, $0.translation.width) }
                .onEnded { value in
                    if value.translation.width > Self.swipeDismissDistance {
                        onDismiss()
                    } else {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { dragOffset = 0 }
                    }
                }
        )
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
