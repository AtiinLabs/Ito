import SwiftUI
import UIKit

/// The Welcome content: the app icon, the title and the three feature rows. Its buttons live with the layout.
struct WelcomeStepView: View {
    var body: some View {
        VStack(spacing: 28) {
            VStack(spacing: 12) {
                OnboardingAppIcon()
                    .frame(width: 96, height: 96)
                    .accessibilityHidden(true)
                Text("Welcome to Ito")
                    .font(.largeTitle.weight(.bold))
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                Text("Read manga, novels and anime from the sources you choose.")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.top, 8)

            VStack(alignment: .leading, spacing: 24) {
                WelcomeFeatureRow(
                    systemImage: "puzzlepiece.extension",
                    title: Text("Plugins Bring the Content"),
                    detail: Text("Each plugin connects Ito to one site or server. You choose what to install.")
                )
                WelcomeFeatureRow(
                    systemImage: "arrow.triangle.2.circlepath",
                    title: Text("Keep Your Place"),
                    detail: Text("Sync progress with AniList, MyAnimeList, MangaBaka or your own server.")
                )
                WelcomeFeatureRow(
                    systemImage: "books.vertical",
                    title: Text("Your Library Stays Here"),
                    detail: Text("Your library is stored on this device. Back it up whenever you like.")
                )
            }
        }
        .frame(maxWidth: .infinity)
    }
}

/// One welcome feature: a decorative icon, a title and a sentence, read as a single element.
private struct WelcomeFeatureRow: View {
    let systemImage: String
    let title: Text
    let detail: Text
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) { icon; text }
            } else {
                HStack(alignment: .top, spacing: 16) { icon; text }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var icon: some View {
        Image(systemName: systemImage)
            .font(.title2)
            .foregroundStyle(Color.accentColor)
            .frame(width: 36)
            .accessibilityHidden(true)
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: 2) {
            title.font(.headline)
            detail
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }
}

/// The app's own icon, read from the bundle; a mint glyph when the file isn't there (previews, tests).
struct OnboardingAppIcon: View {
    var body: some View {
        Group {
            if let icon = Self.bundleIcon {
                Image(uiImage: icon)
                    .resizable()
                    .scaledToFit()
            } else {
                ZStack {
                    Color.accentColor
                    Image(systemName: "books.vertical.fill")
                        .font(.system(size: 44))
                        .foregroundStyle(Color.itoOnAccent)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(Color(.separator), lineWidth: 0.5))
    }

    private static let bundleIcon: UIImage? = {
        guard let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
              let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
              let files = primary["CFBundleIconFiles"] as? [String],
              let name = files.last else { return nil }
        return UIImage(named: name)
    }()
}
