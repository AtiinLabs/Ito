import SwiftUI

/// Compact delay controls drawn over the player, so the video stays visible while subtitles are adjusted.
struct SubtitleDelayOverlay: View {
    @Binding var delay: Double
    let isRemembered: Bool
    let onDone: () -> Void

    private static let range: ClosedRange<Double> = -60...60

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("Subtitle Delay", comment: "Title of the subtitle delay controls shown over the video")
                    .font(.headline)
                Spacer()
                Button {
                    onDone()
                } label: {
                    Text("Done", comment: "Button that closes the subtitle delay controls")
                        .fontWeight(.semibold)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            HStack(spacing: 8) {
                stepButton(-0.5, label: String(localized: "Earlier by 0.5 seconds", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "VoiceOver label for the button that moves subtitles 0.5 seconds earlier"))
                stepButton(-0.1, label: String(localized: "Earlier by 0.1 seconds", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "VoiceOver label for the button that moves subtitles 0.1 seconds earlier"))
                Text(verbatim: valueText)
                    .font(.title3.monospacedDigit())
                    .frame(maxWidth: .infinity)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text("Subtitle delay", comment: "VoiceOver label for the current subtitle delay value"))
                    .accessibilityValue(Text(verbatim: valueText))
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment:
                            adjust(by: 0.1)
                        case .decrement:
                            adjust(by: -0.1)
                        @unknown default:
                            break
                        }
                    }
                stepButton(0.1, label: String(localized: "Later by 0.1 seconds", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "VoiceOver label for the button that moves subtitles 0.1 seconds later"))
                stepButton(0.5, label: String(localized: "Later by 0.5 seconds", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "VoiceOver label for the button that moves subtitles 0.5 seconds later"))
            }
            Text(
                "Earlier shows subtitles sooner; Later shows them after the speech.",
                comment: "Explains what the subtitle delay buttons do"
            )
            .font(.caption)
            .foregroundStyle(.white.opacity(0.85))
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack {
                Text(
                    isRemembered
                        ? String(localized: "Saved for this series", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Footer when the subtitle delay is stored for the series")
                        : String(localized: "For this session", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Footer when the subtitle delay applies only to this playback session")
                )
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.85))
                Spacer()
                Button {
                    delay = 0
                } label: {
                    Text("Reset", comment: "Button that resets the subtitle delay to zero")
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .foregroundStyle(.white)
        .padding(14)
        .frame(maxWidth: 420)
        .background(Color.black.opacity(0.94), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var valueText: String {
        String(format: "%+.1f s", delay)
    }

    private func stepButton(_ step: Double, label: String) -> some View {
        Button {
            adjust(by: step)
        } label: {
            Text(verbatim: String(format: "%+.1f", step))
                .font(.body.monospacedDigit())
                .frame(minWidth: 52, minHeight: 44)
                .background(Color.white.opacity(0.16), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: label))
    }

    /// Moves the delay by one step, rounded to tenths of a second and kept within the supported range.
    private func adjust(by step: Double) {
        let stepped = ((delay + step) * 10).rounded() / 10
        delay = min(max(stepped, Self.range.lowerBound), Self.range.upperBound)
    }
}
