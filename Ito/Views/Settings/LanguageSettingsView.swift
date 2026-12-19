import SwiftUI

/// Settings › Language: the shared list as a pushed screen, or as the detail column beside the categories.
///
/// Pushed, the list updates live as the person chooses but the rest of the app rebuilds its text only when they
/// leave, so the screen is not torn down while they are on it. In a column, the selection lives in the Settings
/// navigator above the rebuild, so the whole window changes language right away and the screen stays selected.
struct LanguageSettingsView: View {
    @ObservedObject private var controller: AppLanguageController
    @Environment(\.paneArrangement) private var arrangement

    init(controller: AppLanguageController) {
        self.controller = controller
    }

    var body: some View {
        LanguageListView(controller: controller, refresh: arrangement == .stack ? .whenLeaving : .immediately)
            .navigationTitle(Text("Language", comment: "Title of the Settings screen where the app's language is chosen"))
            .navigationBarTitleDisplayMode(.inline)
            .onDisappear { controller.flushPendingRefresh() }
            .environment(\.locale, controller.locale)
    }
}

/// The current choice shown beside the Language row in Settings: "Automatic", or the language's own name.
struct LanguageSettingsRowDetail: View {
    @ObservedObject private var controller: AppLanguageController

    init(controller: AppLanguageController) {
        self.controller = controller
    }

    var body: some View {
        Text(verbatim: LanguageListModel.summary(selection: controller.selection, effective: controller.effectiveLanguage))
            .foregroundStyle(.secondary)
    }
}
