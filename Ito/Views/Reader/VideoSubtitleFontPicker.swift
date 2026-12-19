import SwiftUI

extension VideoSubtitleFontFamily {
    /// Name shown in the font list. Bundled family names are brand names and are shown as they are.
    var displayName: String {
        if let stem = bundledFontStem { return stem }
        switch self {
        case .serif:
            return String(localized: "Serif", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitle font option that uses a serif system design")
        case .rounded:
            return String(localized: "Rounded", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitle font option that uses a rounded system design")
        case .monospaced:
            return String(localized: "Monospaced", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitle font option that uses a monospaced system design")
        default:
            return String(localized: "System", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitle font option that uses the system font")
        }
    }
}

/// Pushed font list: system designs first, then the families shipped with Ito.
struct VideoSubtitleFontPicker: View {
    @Binding var fontFamily: VideoSubtitleFontFamily

    private static let systemFamilies: [VideoSubtitleFontFamily] = [.system, .rounded, .serif, .monospaced]
    private static let bundledFamilies: [VideoSubtitleFontFamily] = [
        .lora,
        .karla,
        .rubik,
        .cardo,
        .nunito,
        .merriweather
    ]

    var body: some View {
        List {
            Section {
                ForEach(Self.systemFamilies) { family in
                    fontRow(family)
                }
            }
            Section(header: Text("Included with Ito", comment: "Section header for font families bundled with the app")) {
                ForEach(Self.bundledFamilies) { family in
                    fontRow(family)
                }
            }
        }
        .navigationTitle(Text("Font", comment: "Navigation title for the subtitle font list"))
    }

    private func fontRow(_ family: VideoSubtitleFontFamily) -> some View {
        let isSelected = family == fontFamily
        return Button {
            fontFamily = family
        } label: {
            HStack {
                Text(verbatim: family.displayName)
                    .font(Font(family.uiFont(pointSize: 17, weight: .regular)))
                    .foregroundColor(.primary)
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark")
                        .foregroundColor(.accentColor)
                        .accessibilityHidden(true)
                }
            }
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
