import SwiftUI

/// Settings › Language: the shared list as a pushed screen.
///
/// The list updates live as the person chooses, but the rest of the app rebuilds its text only when they leave,
/// so this screen is not torn down while they are still on it.
struct LanguageSettingsView: View {
    @ObservedObject private var controller: AppLanguageController

    init(controller: AppLanguageController) {
        self.controller = controller
    }

    var body: some View {
        LanguageListView(controller: controller, refresh: .whenLeaving)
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
