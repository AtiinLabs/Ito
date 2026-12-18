import SwiftUI

/// The globe button that shows the current language and opens the language list.
struct LanguageButton: View {
    @ObservedObject var language: AppLanguageController
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(language.effectiveLanguage.endonym, systemImage: "globe")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Color.accentColor.opacity(0.14), in: Capsule())
        }
        .accessibilityLabel(Text(
            "Language: \(language.effectiveLanguage.endonym)",
            comment: "VoiceOver label of the button on the welcome screen that opens the language list. The placeholder is the current language's own name."
        ))
        .accessibilityIdentifier("onboarding-language-button")
    }
}
