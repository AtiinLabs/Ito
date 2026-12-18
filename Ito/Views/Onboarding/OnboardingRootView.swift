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
    /// Held here, above the screens a language change rebuilds, so a sign-in in progress survives it.
    @StateObject private var trackers: TrackerSettingsViewModel

    init(model: OnboardingFlowModel, appScope: AppScope, language: AppLanguageController) {
        self.model = model
        self.appScope = appScope
        self.language = language
        _trackers = StateObject(wrappedValue: appScope.viewFactory.trackingViewFactory.makeTrackerSettingsViewModel())
    }

    var body: some View {
        ZStack {
            OnboardingContentView(model: model, language: language, trackers: trackers)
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
        // Leaving onboarding ends a tracker sign-in. A language change rebuilds the steps but not this view, so it
        // doesn't end one.
        .onDisappear(perform: trackers.cancelOwnedWork)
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
