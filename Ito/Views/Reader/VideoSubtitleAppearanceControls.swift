import SwiftUI
import UIKit

/// Labeled slider with a formatted value, used by the subtitle appearance editor.
struct VideoSubtitleSliderRow: View {
    let title: Text
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let display: (Double) -> String
    var accessibilityID = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                title
                Spacer()
                Text(verbatim: display(value))
                    .foregroundColor(.secondary)
                    .monospacedDigit()
            }
            Slider(value: $value, in: range, step: step)
                .accessibilityIdentifier(accessibilityID)
        }
    }
}

/// Swatch palette plus a custom color picker for one subtitle color.
struct VideoSubtitleColorRow: View {
    static let palette: [VideoSubtitleColor] = [
        VideoSubtitleColor(red: 1, green: 1, blue: 1),
        VideoSubtitleColor(red: 1, green: 0.92, blue: 0.23),
        VideoSubtitleColor(red: 0.4, green: 0.9, blue: 1),
        VideoSubtitleColor(red: 0.55, green: 1, blue: 0.55),
        VideoSubtitleColor(red: 0.5, green: 0.5, blue: 0.5),
        VideoSubtitleColor(red: 0, green: 0, blue: 0)
    ]

    let title: Text
    @Binding var color: VideoSubtitleColor

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            title
            HStack(spacing: 12) {
                ForEach(Self.palette.indices, id: \.self) { index in
                    swatch(Self.palette[index])
                }
                ColorPicker(selection: customColor, supportsOpacity: false) {
                    Text("Custom Color", comment: "Label for the custom subtitle color picker")
                }
                .labelsHidden()
            }
        }
    }

    private func swatch(_ value: VideoSubtitleColor) -> some View {
        let isSelected = value == color
        return Button {
            color = value
        } label: {
            Circle()
                .fill(value.color)
                .frame(width: 28, height: 28)
                .overlay(
                    Circle().stroke(
                        isSelected ? Color.accentColor : Color.secondary.opacity(0.4),
                        lineWidth: isSelected ? 3 : 1
                    )
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Color swatch", comment: "Accessibility label for a preset subtitle color swatch"))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var customColor: Binding<Color> {
        Binding(
            get: { color.color },
            set: { newValue in
                var red: CGFloat = 0
                var green: CGFloat = 0
                var blue: CGFloat = 0
                var alpha: CGFloat = 0
                guard UIColor(newValue).getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return }
                color = VideoSubtitleColor(red: Double(red), green: Double(green), blue: Double(blue))
            }
        )
    }
}
