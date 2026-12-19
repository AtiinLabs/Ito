import SwiftUI
import UIKit

/// The non-modal capsule shown after an automatic subtitle choice, or when found subtitles are available but not picked.
/// Swiping it away, or letting it hide after a while, keeps the automatic choice; VoiceOver users dismiss it with an
/// action instead, since it stays while VoiceOver runs.
struct SubtitleAutoPickBanner: View {
    let state: SubtitleFinderBannerState
    let onKeep: () -> Void
    let onUndo: () -> Void
    let onShow: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var drag: CGSize = .zero

    private static let autoHideNanoseconds: UInt64 = 3_000_000_000
    /// How far a swipe up or sideways must travel to dismiss.
    private static let dismissDistance: CGFloat = 40

    var body: some View {
        if let announcement {
            HStack(spacing: 10) {
                Image(systemName: "captions.bubble.fill")
                    .font(.subheadline)
                    .foregroundColor(.white.opacity(0.85))
                    .accessibilityHidden(true)
                labels
                action
            }
            .padding(.leading, 14)
            .padding(.trailing, 6)
            .frame(minHeight: 44)
            .background(Capsule().fill(Color.black.opacity(0.78)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.3), radius: 8, y: 2)
            .offset(x: drag.width, y: min(0, drag.height))
            .opacity(1 - min(max(abs(drag.width), -drag.height) / 160, 0.6))
            .animation(.spring(response: 0.3, dampingFraction: 0.8), value: drag == .zero)
            .gesture(swipeToDismiss)
            .accessibilityElement(children: .contain)
            .accessibilityAction(named: Text("Dismiss", comment: "VoiceOver action that hides the subtitle notice and keeps the current subtitles.")) {
                onKeep()
            }
            .accessibilityAction(.escape, onKeep)
            .accessibilityIdentifier("videoSubtitleBanner")
            .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            .task(id: state) {
                UIAccessibility.post(notification: .announcement, argument: announcement)
                guard !UIAccessibility.isVoiceOverRunning else { return }
                do {
                    try await Task.sleep(nanoseconds: Self.autoHideNanoseconds)
                } catch {
                    return
                }
                onKeep()
            }
        }
    }

    /// Up or sideways past the threshold dismisses and keeps the choice; anything shorter springs back.
    private var swipeToDismiss: some Gesture {
        DragGesture(minimumDistance: 10)
            .updating($drag) { value, state, _ in state = value.translation }
            .onEnded { value in
                let moved = value.translation
                if -moved.height > Self.dismissDistance || abs(moved.width) > Self.dismissDistance * 2 {
                    onKeep()
                }
            }
    }

    @ViewBuilder
    private var labels: some View {
        switch state {
        case .hidden:
            EmptyView()
        case let .usingAuto(languageName, providerName):
            HStack(spacing: 6) {
                Text("\(languageName) subtitles", comment: "Subtitle notice title after an automatic choice. The placeholder is the subtitle language name.")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.white)
                Text(verbatim: providerName)
                    .font(.subheadline)
                    .foregroundColor(.white.opacity(0.6))
            }
            .lineLimit(1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: announcement ?? ""))
        case .chooseAvailable:
            Text("Subtitles found", comment: "Banner shown when subtitles were found for this episode but none is selected yet.")
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.white)
                .lineLimit(1)
        }
    }

    /// The full sentence, for VoiceOver.
    private var announcement: String? {
        switch state {
        case .hidden:
            return nil
        case let .usingAuto(languageName, providerName):
            return String(
                localized: "Using \(languageName) subtitles from \(providerName)",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "Banner after an automatic subtitle choice. First placeholder is the subtitle language name, second is the subtitle provider name."
            )
        case .chooseAvailable:
            return String(
                localized: "Subtitles found",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "Banner shown when subtitles were found for this episode but none is selected yet."
            )
        }
    }

    @ViewBuilder
    private var action: some View {
        if case .usingAuto = state {
            actionButton(onUndo) {
                Text("Undo", comment: "Button that undoes an automatic subtitle choice and returns to the previous subtitle track.")
            }
        } else {
            actionButton(onShow) {
                Text("Show", comment: "Button that opens the subtitle search sheet to choose from found subtitles.")
            }
        }
    }

    private func actionButton(_ perform: @escaping () -> Void, @ViewBuilder label: () -> Text) -> some View {
        Button(action: perform) {
            label()
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.accentColor)
                .padding(.horizontal, 10)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
