import SwiftUI

/// The language list shared by Settings › Language and the welcome screen's language sheet.
///
/// Choosing a row applies right away through the controller. `refresh` only says when the rest of the app
/// rebuilds its text: the sheet refreshes the screen behind it at once, Settings waits until the person leaves
/// so the screen they are looking at is not rebuilt under them.
///
/// The controller is passed in, not read from the environment, because sheets and pane detail columns do not
/// reliably inherit environment objects.
struct LanguageListView: View {
    @ObservedObject private var controller: AppLanguageController
    private let refresh: AppLanguageRefreshTiming

    init(controller: AppLanguageController, refresh: AppLanguageRefreshTiming) {
        self.controller = controller
        self.refresh = refresh
    }

    var body: some View {
        let model = LanguageListModel(
            rows: controller.rows,
            selection: controller.selection,
            resolvedAutomatic: controller.resolvedAutomaticLanguage,
            locale: controller.locale
        )
        List {
            Section(footer: languageFooter) {
                ForEach(model.rows) { row in
                    LanguageRowView(row: row) {
                        controller.select(row.selection, refresh: refresh)
                    }
                }
            }

            Section(footer: translationFooter) {
                Link(destination: AppLanguageController.helpTranslateURL) {
                    HStack {
                        Text("Help Translate Ito", comment: "Link in the language list that opens Ito's translation project on Weblate in the browser")
                        Spacer(minLength: ItoSpacing.sm)
                        Image(systemName: "arrow.up.right")
                            .font(.footnote.weight(.semibold))
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityIdentifier("languageHelpTranslate")
            }
        }
        .listStyle(.insetGrouped)
        // The list renders in the language being chosen, even where the surrounding environment has not caught up.
        .environment(\.locale, controller.locale)
    }

    private var languageFooter: some View {
        Text(
            "Changes apply right away. Automatic follows your device’s language when Ito offers it, or uses English otherwise. Untranslated text appears in English.",
            comment: "Footer explaining the in-app language picker, automatic selection, and English fallback."
        )
    }

    private var translationFooter: some View {
        Text(
            "Translations come from volunteers on Weblate. Percentages are measured when Ito is built.",
            comment: "Footer under the Help Translate Ito link in the language list"
        )
    }
}

private struct LanguageRowView: View {
    let row: LanguageListModel.Row
    let action: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var selectedTraits: AccessibilityTraits {
        row.isSelected ? .isSelected : []
    }

    var body: some View {
        Button(action: action) {
            content
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selectedTraits)
        .accessibilityIdentifier("languageRow.\(row.id)")
    }

    @ViewBuilder
    private var content: some View {
        if dynamicTypeSize.isAccessibilitySize {
            // The names need the full width at accessibility sizes, so the share moves under them.
            HStack(alignment: .top, spacing: ItoSpacing.md) {
                VStack(alignment: .leading, spacing: ItoSpacing.sm) {
                    titles
                    if let share = row.share {
                        LanguageShareMeter(share: share, alignment: .leading)
                    }
                }
                Spacer(minLength: ItoSpacing.sm)
                checkmark
            }
        } else {
            HStack(spacing: ItoSpacing.md) {
                titles
                Spacer(minLength: ItoSpacing.sm)
                if let share = row.share {
                    LanguageShareMeter(share: share, alignment: .trailing)
                }
                checkmark
            }
        }
    }

    private var titles: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: row.title)
                .foregroundStyle(.primary)
            if let subtitle = row.subtitle {
                Text(verbatim: subtitle)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Always laid out, so the progress bars of selected and unselected rows line up.
    private var checkmark: some View {
        Image(systemName: "checkmark")
            .font(.body.weight(.semibold))
            .foregroundStyle(Color.itoAccent)
            .opacity(row.isSelected ? 1 : 0)
            .accessibilityHidden(true)
    }
}

/// A language's translated share: a thin bar with its label beneath.
private struct LanguageShareMeter: View {
    let share: LanguageListModel.Share
    let alignment: HorizontalAlignment

    private static let barWidth: CGFloat = 64
    private static let barHeight: CGFloat = 6

    var body: some View {
        VStack(alignment: alignment, spacing: ItoSpacing.xs) {
            // Decorative: the label beside it carries the same information.
            ZStack(alignment: .leading) {
                Capsule().fill(Color(.systemFill))
                Capsule()
                    .fill(Color.itoAccent)
                    .frame(width: Self.barWidth * CGFloat(min(max(share.fraction, 0), 1)))
            }
            .frame(width: Self.barWidth, height: Self.barHeight)
            .accessibilityHidden(true)

            Text(verbatim: share.text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityLabel(share.accessibilityText)
        }
    }
}
