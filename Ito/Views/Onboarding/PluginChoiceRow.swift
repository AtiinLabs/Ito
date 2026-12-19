import SwiftUI

/// One plugin in the Choose a Plugin list. The whole row is the button; a trailing checkmark marks the choice.
struct PluginChoiceRow: View {
    let row: OnboardingFlowModel.Row
    let repositoryURL: String
    let isSelected: Bool
    /// Another plugin is installing, so every row is dimmed and inert.
    let isLocked: Bool
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Button(action: action) {
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 8) {
                        icon
                        text
                        trailing
                    }
                } else {
                    HStack(spacing: 14) {
                        icon
                        text
                        Spacer(minLength: 8)
                        trailing
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!row.isSelectable || isLocked)
        .opacity(row.isSelectable ? (isLocked ? 0.5 : 1) : 0.5)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("onboarding-plugin-\(row.id)")
    }

    private var icon: some View {
        RepoPackageIconView(package: row.package, repositoryURL: repositoryURL, size: 44)
            .accessibilityHidden(true)
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: 2) {
            // Plugin names and summaries come from the plugin list and are shown as published.
            Text(verbatim: row.package.name)
                .font(.headline)
                .foregroundStyle(.primary)
            if row.availability == .incompatible {
                Text("Needs a newer version of Ito")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                Text(verbatim: row.subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.leading)
    }

    @ViewBuilder
    private var trailing: some View {
        if row.availability == .installed {
            Text("Installed")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        if isSelected {
            Image(systemName: "checkmark")
                .font(.body.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
        }
    }
}
