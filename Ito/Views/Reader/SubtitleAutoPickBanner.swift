import SwiftUI
import UIKit

/// The non-modal banner shown after an automatic subtitle choice, or when found subtitles are available but not picked.
/// It hides itself after a while unless VoiceOver is running, which keeps the automatic choice.
struct SubtitleAutoPickBanner: View {
    let state: SubtitleFinderBannerState
    let onKeep: () -> Void
    let onUndo: () -> Void
    let onShow: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let autoHideNanoseconds: UInt64 = 8_000_000_000

    var body: some View {
        if let message {
            HStack(spacing: 8) {
                Text(message)
                    .font(.subheadline)
                    .foregroundColor(.primary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                actions
            }
            .padding(.leading, 12)
            .padding(.trailing, 4)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.ultraThinMaterial))
            .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            .task(id: state) {
                UIAccessibility.post(notification: .announcement, argument: message)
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

    private var message: String? {
        switch state {
        case .hidden:
            return nil
        case let .usingAuto(languageName, providerName):
            return String(
                localized: "Using \(languageName) subtitles from \(providerName)",
                comment: "Banner after an automatic subtitle choice. First placeholder is the subtitle language name, second is the subtitle provider name."
            )
        case .chooseAvailable:
            return String(
                localized: "Subtitles found",
                comment: "Banner shown when subtitles were found for this episode but none is selected yet."
            )
        }
    }

    @ViewBuilder
    private var actions: some View {
        if case .usingAuto = state {
            Button(action: onKeep) {
                Text("Keep", comment: "Button that keeps the automatically chosen subtitles.")
                    .font(.subheadline.weight(.semibold))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button(action: onUndo) {
                Text("Undo", comment: "Button that undoes an automatic subtitle choice and returns to the previous subtitle track.")
                    .font(.subheadline.weight(.semibold))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            Button(action: onShow) {
                Text("Show", comment: "Button that opens the subtitle search sheet to choose from found subtitles.")
                    .font(.subheadline.weight(.semibold))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }
}
