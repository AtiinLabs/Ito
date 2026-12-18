import SwiftUI
import ito_runner

/// Minimal next-episode control shown over the video in the Skip button's place: a "Next Episode" pill whose fill
/// tracks the autoplay countdown, with a small close button. Closing it, or swiping it right, hides it and cancels
/// autoplay for this episode. Presentation only: the view model owns the offer and both actions.
struct VideoUpNextCard: View {
    let offer: UpNextOffer
    let onPlay: () -> Void
    let onDismiss: () -> Void

    @GestureState private var dragOffset: CGFloat = 0
    @ScaledMetric(relativeTo: .caption2) private var closeDiameter: CGFloat = 26
    private static let swipeDismissDistance: CGFloat = 60

    var body: some View {
        HStack(spacing: 8) {
            // A tap gesture rather than a Button: a Button still fires when a swipe lifts over it, which would start
            // the next episode instead of dismissing.
            playLabel
                .onTapGesture(perform: onPlay)
                .accessibilityElement(children: .ignore)
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(Text("Next Episode", comment: "Button that plays the next episode now"))
                .accessibilityValue(Text(verbatim: Self.episodeLine(offer)))
                .accessibilityAction(.default, onPlay)
                .accessibilityIdentifier("videoUpNextPlay")
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: closeDiameter, height: closeDiameter)
                    .background(.black.opacity(0.6), in: Circle())
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Hide Next Episode", comment: "VoiceOver label of the small close button beside the next episode button; hiding it also cancels autoplay for this episode"))
            .accessibilityHint(Text("Cancels autoplay for this episode.", comment: "VoiceOver hint of the small close button beside the next episode button"))
            .accessibilityIdentifier("videoUpNextDismiss")
        }
        // Keep the row on screen at the largest accessibility text sizes.
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .offset(x: dragOffset)
        .opacity(1 - min(dragOffset / (Self.swipeDismissDistance * 2), 0.6))
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: dragOffset == 0)
        .gesture(
            DragGesture(minimumDistance: 12)
                .updating($dragOffset) { value, state, _ in state = max(0, value.translation.width) }
                .onEnded { value in
                    if value.translation.width > Self.swipeDismissDistance { onDismiss() }
                }
        )
        // Keep the buttons as their own elements; an identifier on a plain container would replace theirs.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("videoUpNext")
    }

    private var playLabel: some View {
        Label {
            Text("Next Episode", comment: "Button that plays the next episode now")
                .lineLimit(1)
        } icon: {
            Image(systemName: "play.fill")
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.black)
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .background {
            // Fills from left to right as the countdown runs down: empty at 10 seconds, full at 0. The track is
            // opaque grey so the fill reads over bright frames too.
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    offer.secondsRemaining == nil ? Color.white : Color(white: 0.62)
                    Color.white
                        .frame(width: proxy.size.width * progressFraction)
                }
            }
        }
        .clipShape(Capsule())
        .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
        .contentShape(Capsule())
    }

    private var progressFraction: CGFloat {
        guard let remaining = offer.secondsRemaining else { return 0 }
        return CGFloat(min(max(10 - remaining, 0), 10)) / 10
    }

    /// "Episode 2 · Title", "Episode 2", or the title alone; read by VoiceOver as the button's value.
    static func episodeLine(_ offer: UpNextOffer) -> String {
        switch (offer.episodeNumber, offer.title) {
        case let (number?, title?):
            return String(localized: "Episode \(number) · \(title)", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "VoiceOver hint of the next episode button with the episode number and title; the · separates them")
        case let (number?, nil):
            return String(localized: "Episode \(number)", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "VoiceOver hint of the next episode button with only the episode number")
        case let (nil, title?):
            return title
        case (nil, nil):
            return String(localized: "Next episode", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "VoiceOver hint of the next episode button when the episode has neither a number nor a title")
        }
    }

    /// VoiceOver text posted once when the card first appears for an episode.
    static func announcement(for offer: UpNextOffer) -> String {
        switch (offer.episodeNumber, offer.title) {
        case let (number?, title?):
            return String(localized: "Up next: Episode \(number) · \(title)", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "VoiceOver announcement when the next episode card appears, with episode number and title")
        case let (number?, nil):
            return String(localized: "Up next: Episode \(number)", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "VoiceOver announcement when the next episode card appears, with only the episode number")
        case let (nil, title?):
            return String(localized: "Up next: \(title)", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "VoiceOver announcement when the next episode card appears, with only the episode title")
        case (nil, nil):
            return String(localized: "Up next", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "VoiceOver announcement when the next episode card appears for an episode with no number or title")
        }
    }
}
