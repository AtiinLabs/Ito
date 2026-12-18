import SwiftUI
import UIKit

/// First-run onboarding, shown in place of the tab bar until the flow finishes.
///
/// The sheets are attached to a stable container, while the screens inside it are re-identified when the language
/// changes. That way the language list stays open and updates under the person's finger as the screens behind it
/// switch language.
struct OnboardingRootView: View {
    @ObservedObject var model: OnboardingFlowModel
    let appScope: AppScope
    @ObservedObject var language: AppLanguageController

    var body: some View {
        ZStack {
            OnboardingContentView(model: model, language: language)
                .id(language.contentRevision)
        }
        .sheet(
            item: Binding(
                get: { model.sheet },
                set: { if $0 == nil { model.sheetDismissed() } }
            ),
            onDismiss: model.sheetDidFinishDismissing
        ) { sheet in
            sheetContent(sheet)
        }
        .modifier(PluginActionPresentationAttachment(presenter: appScope.dependencies.platform?.actionPresenter))
        .onReceive(model.announcements) { message in
            UIAccessibility.post(notification: .announcement, argument: message)
        }
    }

    @ViewBuilder
    private func sheetContent(_ sheet: OnboardingFlowModel.Sheet) -> some View {
        switch sheet {
        case .language:
            LanguageSheetView(controller: language, onDone: model.sheetDismissed)
        case .restore:
            NavigationView {
                appScope.viewFactory.makeOnboardingRestoreView()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(action: model.sheetDismissed) {
                                Text("Close", comment: "Button that closes the restore-from-backup sheet during first-run setup.")
                            }
                        }
                    }
            }
            .navigationViewStyle(.stack)
        case .settings(let pluginID):
            appScope.viewFactory.makePluginSettingsSheet(pluginID: pluginID)
        case .consent(let pluginID):
            if let platformViews = appScope.viewFactory.platformViews {
                platformViews.consentSheet(pluginID: pluginID, onFinished: model.sheetDismissed)
            }
        }
    }
}
