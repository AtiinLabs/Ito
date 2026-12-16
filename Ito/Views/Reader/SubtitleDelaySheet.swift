import SwiftUI

/// Adjusts the delay of the active subtitle track in seconds. Pure view: the host owns persistence.
struct SubtitleDelaySheet: View {
    static let range: ClosedRange<Double> = -60...60
    static let sliderStep = 0.1
    static let buttonStep = 0.5

    @Binding var delay: Double
    let trackTitle: String
    let onDone: () -> Void

    var body: some View {
        NavigationView {
            Form {
                Section {
                    Text(verbatim: trackTitle)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("subtitleDelay.trackTitle")
                    HStack(spacing: 12) {
                        stepButton(
                            systemImage: "minus",
                            delta: -Self.buttonStep,
                            label: Text("Earlier by 0.5 seconds", comment: "Accessibility label for the button that shows subtitles half a second earlier")
                        )
                        Spacer()
                        Text(verbatim: Self.formatted(delay))
                            .font(.title2.monospacedDigit())
                            .accessibilityIdentifier("subtitleDelay.value")
                        Spacer()
                        stepButton(
                            systemImage: "plus",
                            delta: Self.buttonStep,
                            label: Text("Later by 0.5 seconds", comment: "Accessibility label for the button that shows subtitles half a second later")
                        )
                    }
                    Slider(value: $delay, in: Self.range, step: Self.sliderStep) {
                        Text("Subtitle Delay", comment: "Accessibility label for the subtitle delay slider")
                    } minimumValueLabel: {
                        Text("Earlier", comment: "Label at the earlier end of the subtitle delay slider")
                    } maximumValueLabel: {
                        Text("Later", comment: "Label at the later end of the subtitle delay slider")
                    }
                    .accessibilityIdentifier("subtitleDelay.slider")
                }
                Section {
                    Button {
                        delay = 0
                    } label: {
                        Text("Reset to 0.0 s", comment: "Button that resets the subtitle delay to zero")
                    }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("subtitleDelay.reset")
                } footer: {
                    Text("Saved for this series and used for this subtitle track only.", comment: "Footer explaining where the subtitle delay is saved")
                }
            }
            .navigationTitle(Text("Subtitle Delay", comment: "Title of the subtitle delay sheet"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        onDone()
                    } label: {
                        Text("Done", comment: "Button that closes the subtitle delay sheet")
                    }
                    .accessibilityIdentifier("subtitleDelay.done")
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func stepButton(systemImage: String, delta: Double, label: Text) -> some View {
        Button {
            delay = Self.clamped(delay + delta)
        } label: {
            Image(systemName: systemImage)
                .font(.title2)
                .frame(minWidth: 44, minHeight: 44)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(label)
    }

    /// Rounds to the slider step and keeps the value inside the allowed range.
    static func clamped(_ value: Double) -> Double {
        let rounded = (value * 10).rounded() / 10
        return min(max(rounded, range.lowerBound), range.upperBound)
    }

    static func formatted(_ value: Double) -> String {
        let number = clamped(value).formatted(
            .number.precision(.fractionLength(1)).sign(strategy: .always(includingZero: true))
        )
        return String(
            format: String(localized: "%@ s", comment: "Subtitle delay value: a signed number of seconds, for example +1.5 s"),
            number
        )
    }
}
