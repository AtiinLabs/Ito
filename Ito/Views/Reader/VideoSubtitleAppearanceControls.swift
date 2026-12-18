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
                .accessibilityLabel(title)
                .accessibilityValue(Text(verbatim: display(value)))
                .accessibilityIdentifier(accessibilityID)
        }
    }
}

/// Swatch palette plus a custom color picker for one subtitle color.
struct VideoSubtitleColorRow: View {
    /// A preset swatch with the name VoiceOver reads for it.
    struct Swatch: Identifiable {
        let name: String
        let color: VideoSubtitleColor

        var id: String { name }
    }

    /// Hit target of each swatch. The visible circle is smaller; the rest is tappable padding.
    private static let swatchSize: CGFloat = 44
    private static let swatchCircleSize: CGFloat = 28

    static var palette: [Swatch] {
        [
            Swatch(
                name: String(localized: "White", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Name of the white subtitle color swatch"),
                color: VideoSubtitleColor(red: 1, green: 1, blue: 1)
            ),
            Swatch(
                name: String(localized: "Yellow", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Name of the yellow subtitle color swatch"),
                color: VideoSubtitleColor(red: 1, green: 0.92, blue: 0.23)
            ),
            Swatch(
                name: String(localized: "Light Blue", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Name of the light blue subtitle color swatch"),
                color: VideoSubtitleColor(red: 0.4, green: 0.9, blue: 1)
            ),
            Swatch(
                name: String(localized: "Light Green", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Name of the light green subtitle color swatch"),
                color: VideoSubtitleColor(red: 0.55, green: 1, blue: 0.55)
            ),
            Swatch(
                name: String(localized: "Gray", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Name of the gray subtitle color swatch"),
                color: VideoSubtitleColor(red: 0.5, green: 0.5, blue: 0.5)
            ),
            Swatch(
                name: String(localized: "Black", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Name of the black subtitle color swatch"),
                color: VideoSubtitleColor(red: 0, green: 0, blue: 0)
            )
        ]
    }

    let title: Text
    @Binding var color: VideoSubtitleColor

    var body: some View {
        let swatches = Self.palette
        VStack(alignment: .leading, spacing: 10) {
            title
            HStack(spacing: 4) {
                ForEach(swatches) { swatch in
                    swatchButton(swatch)
                }
                ColorPicker(selection: customColor, supportsOpacity: false) {
                    Text("Custom Color", comment: "Label for the custom subtitle color picker")
                }
                .labelsHidden()
            }
        }
    }

    private func swatchButton(_ swatch: Swatch) -> some View {
        let isSelected = swatch.color == color
        return Button {
            color = swatch.color
        } label: {
            Circle()
                .fill(swatch.color.color)
                .frame(width: Self.swatchCircleSize, height: Self.swatchCircleSize)
                .overlay(
                    Circle().stroke(
                        isSelected ? Color.accentColor : Color.secondary.opacity(0.4),
                        lineWidth: isSelected ? 3 : 1
                    )
                )
                .frame(width: Self.swatchSize, height: Self.swatchSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: swatch.name))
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
