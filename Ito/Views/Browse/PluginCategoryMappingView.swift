import SwiftUI

/// Chooses where each server category goes in Ito. Nothing is mapped or created until the user chooses it.
/// Hosted inside a `NavigationView`.
struct PluginCategoryMappingView: View {
    @StateObject private var model: PluginCategoryMappingViewModel
    @Environment(\.sizeCategory) private var sizeCategory

    init(model: @autoclosure @escaping () -> PluginCategoryMappingViewModel) {
        _model = StateObject(wrappedValue: model())
    }

    var body: some View {
        List {
            switch model.phase {
            case .unavailable:
                Section {
                    Text("Server access is off. Review it to map categories.",
                         comment: "Shown on Category Mapping when the server connection is off")
                }
            case .loading where model.rows.isEmpty:
                Section { ProgressView() }
            case .failed(.loadFailed):
                Section {
                    Text("Ito couldn't read the server's categories.", comment: "Shown when the server's category list can't be read")
                    Button {
                        Task { await model.load() }
                    } label: {
                        Text("Try Again", comment: "Reloads the server's categories").frame(minHeight: 44, alignment: .leading)
                    }
                }
            default:
                content
            }
        }
        .navigationTitle(Text("Category Mapping", comment: "Title of the screen mapping server categories to Ito categories"))
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.load() }
    }

    @ViewBuilder
    private var content: some View {
        if case .failed(.updateFailed) = model.phase {
            Section {
                Text("Couldn't save that choice. Ito reloaded the current mapping.", comment: "Shown when a category mapping change failed")
            }
        }
        Section {
            Text("Choose where each server category goes in Ito.", comment: "Instruction at the top of Category Mapping")
        }
        Section {
            ForEach(model.rows) { row in
                rowView(row)
            }
        } header: {
            Text("Server Categories", comment: "Section header listing the server's categories")
        } footer: {
            Text("Ito suggests matching names but never maps or creates a category until you choose. The server's Default category is never mapped.",
                 comment: "Footer explaining mapping is always an explicit choice")
        }
    }

    @ViewBuilder
    private func rowView(_ row: PluginCategoryMappingViewModel.Row) -> some View {
        let link = NavigationLink {
            PluginCategoryChoiceView(model: model, remoteID: row.id)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: row.remoteName)
                Text(verbatim: detail(row.state)).font(.footnote).foregroundColor(.secondary)
            }
            .frame(minHeight: 44, alignment: .leading)
        }
        if let action = quickAction(row) {
            if sizeCategory.isAccessibilityCategory {
                VStack(alignment: .leading, spacing: 8) { link; actionButton(action, row: row) }
            } else {
                HStack { link; actionButton(action, row: row) }
            }
        } else {
            link
        }
    }

    private enum QuickAction {
        case useSuggestion(PluginLocalCategoryChoice)
        case create
        case confirmRestored
    }

    private func quickAction(_ row: PluginCategoryMappingViewModel.Row) -> QuickAction? {
        switch row.state {
        case .mapped:
            return nil
        case .unmapped(let suggestion):
            if let suggestion { return .useSuggestion(suggestion) }
            return row.canCreateLocalCategory ? .create : nil
        case .restored(_, let onServer):
            return onServer ? .confirmRestored : nil
        }
    }

    private func actionButton(_ action: QuickAction, row: PluginCategoryMappingViewModel.Row) -> some View {
        Button {
            Task {
                switch action {
                case .useSuggestion(let choice): await model.choose(choice, for: row.id)
                case .create: await model.createAndMap(remoteID: row.id)
                case .confirmRestored: await model.confirmRestored(remoteID: row.id)
                }
            }
        } label: {
            switch action {
            case .useSuggestion:
                Text("Use Suggestion", comment: "Button that maps a server category to the suggested Ito category")
            case .create:
                Text("Create in Ito", comment: "Button that creates an Ito category named after the server category and maps to it")
            case .confirmRestored:
                Text("Confirm", comment: "Button that confirms a category mapping restored from a backup against this server")
            }
        }
        .buttonStyle(.borderless)
        .frame(minHeight: 44)
    }

    private func detail(_ state: PluginCategoryMappingViewModel.Row.State) -> String {
        switch state {
        case .mapped(let choice):
            return String(localized: "Maps to Ito: \(choice.name)", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Category mapping status. The placeholder is the Ito category name.")
        case .unmapped(let suggestion):
            if let suggestion {
                return String(localized: "Suggested: \(suggestion.name)", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Category mapping suggestion. The placeholder is an Ito category with the same name.")
            }
            return String(localized: "Suggested: no match in Ito", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Category mapping status when no Ito category has the same name")
        case .restored(let choice, let onServer):
            if onServer {
                return String(localized: "Restored from a backup: \(choice.name). Not active until you confirm.", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Category mapping status for a mapping restored from a backup. The placeholder is the Ito category name.")
            }
            return String(localized: "Restored from a backup: \(choice.name). The server no longer lists this category.", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Category mapping status for a restored mapping the server no longer lists. The placeholder is the Ito category name.")
        }
    }
}

/// The choices for one server category: Don't Sync, any Ito category, or a new Ito category named after it.
private struct PluginCategoryChoiceView: View {
    @ObservedObject var model: PluginCategoryMappingViewModel
    let remoteID: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            if let row = model.currentRow(id: remoteID) {
                Section {
                    choiceButton(selected: isUnmapped(row)) {
                        await model.dontSync(remoteID: remoteID)
                    } label: {
                        Text("Don't Sync", comment: "Choice that leaves a server category unmapped")
                    }
                    ForEach(model.choices) { choice in
                        choiceButton(selected: isMapped(row, to: choice)) {
                            await model.choose(choice, for: remoteID)
                        } label: {
                            Text(verbatim: choice.name)
                        }
                    }
                } header: {
                    Text(verbatim: row.remoteName)
                }
                if row.canCreateLocalCategory {
                    Section {
                        choiceButton(selected: false) {
                            await model.createAndMap(remoteID: remoteID)
                        } label: {
                            Text("Create Ito Category “\(row.remoteName)”", comment: "Choice that creates an Ito category named after the server category. The placeholder is the name.")
                        }
                    }
                }
            }
        }
        .navigationTitle(Text("Map Category", comment: "Title of the screen choosing the Ito category for one server category"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func isUnmapped(_ row: PluginCategoryMappingViewModel.Row) -> Bool {
        if case .unmapped = row.state { return true }
        return false
    }

    private func isMapped(_ row: PluginCategoryMappingViewModel.Row, to choice: PluginLocalCategoryChoice) -> Bool {
        if case .mapped(let current) = row.state { return current.id == choice.id }
        return false
    }

    private func choiceButton<Label: View>(
        selected: Bool, action: @escaping () async -> Void, @ViewBuilder label: () -> Label
    ) -> some View {
        Button {
            Task {
                await action()
                dismiss()
            }
        } label: {
            HStack {
                label()
                Spacer()
                if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
            }
            .frame(minHeight: 44)
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
