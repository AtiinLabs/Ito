import SwiftUI

/// The onboarding screens arranged for the window: one column, one readable column, or two panes.
struct OnboardingContentView: View {
    @ObservedObject var model: OnboardingFlowModel
    @ObservedObject var language: AppLanguageController
    let trackers: TrackerSettingsViewModel
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        WidthClassReader { widthClass, _ in
            let layout = OnboardingLayout.make(
                widthClass: widthClass,
                isAccessibilitySize: dynamicTypeSize.isAccessibilitySize,
                verticalSizeClass: verticalSizeClass
            )
            ZStack {
                Color(.systemBackground).ignoresSafeArea()
                switch layout.arrangement {
                case .singleColumn:
                    singleColumn(layout: layout)
                case .readableColumn:
                    singleColumn(layout: layout)
                        .frame(maxWidth: OnboardingLayout.readableColumnWidth)
                case .twoPanes:
                    twoPanes(layout: layout)
                }
            }
        }
    }

    // MARK: Arrangements

    /// One step at a time, with Back and Skip in the navigation bar.
    private func singleColumn(layout: OnboardingLayout) -> some View {
        NavigationView {
            Group {
                switch model.step {
                case .welcome:
                    welcome(layout: layout, showsContinue: true)
                case .choose:
                    ChoosePluginStepView(model: model, layout: layout, isWide: false)
                case .installed:
                    InstalledStepView(model: model, layout: layout, isWide: false)
                case .trackers:
                    TrackersStepView(model: model, trackers: trackers, layout: layout, isWide: false)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarHidden(model.step == .installed)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) { singleColumnLeadingItem }
                ToolbarItem(placement: .navigationBarTrailing) { singleColumnTrailingItem }
            }
        }
        .navigationViewStyle(.stack)
    }

    /// The welcome on the leading pane, the current step on the trailing pane, which has its own Skip.
    private func twoPanes(layout: OnboardingLayout) -> some View {
        HStack(spacing: 0) {
            NavigationView {
                welcome(layout: layout, showsContinue: false)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .navigationBarTrailing) { languageButton }
                    }
            }
            .navigationViewStyle(.stack)

            Divider()

            NavigationView {
                Group {
                    switch model.step {
                    case .installed:
                        InstalledStepView(model: model, layout: layout, isWide: true)
                    case .trackers:
                        TrackersStepView(model: model, trackers: trackers, layout: layout, isWide: true)
                    case .welcome, .choose:
                        ChoosePluginStepView(model: model, layout: layout, isWide: true)
                    }
                }
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) { trailingPaneItem }
                }
            }
            .navigationViewStyle(.stack)
        }
    }

    // MARK: Pieces

    private func welcome(layout: OnboardingLayout, showsContinue: Bool) -> some View {
        OnboardingStepScaffold(layout: layout) {
            WelcomeStepView()
        } primary: {
            if showsContinue {
                OnboardingPrimaryButton(action: model.continueFromWelcome) {
                    Text("Continue", comment: "Button that goes on to the next step.")
                }
                .accessibilityIdentifier("onboarding-primary")
            }
        } secondary: {
            OnboardingSecondaryButton(action: model.presentRestore) {
                Text("Restore from Backup", comment: "Button on the welcome screen that restores a library from a backup file instead of starting fresh.")
            }
            .accessibilityIdentifier("onboarding-restore")
        } footnote: {
            EmptyView()
        }
    }

    @ViewBuilder
    private var singleColumnLeadingItem: some View {
        if model.step == .choose { backButton }
    }

    @ViewBuilder
    private var singleColumnTrailingItem: some View {
        switch model.step {
        case .welcome: languageButton
        case .choose: skipOrCancelButton
        case .installed: EmptyView()
        case .trackers: skipTrackersButton
        }
    }

    @ViewBuilder
    private var trailingPaneItem: some View {
        switch model.step {
        case .welcome, .choose: skipOrCancelButton
        case .installed: EmptyView()
        case .trackers: skipTrackersButton
        }
    }

    private var skipTrackersButton: some View {
        Button(action: model.finishTrackerStep) {
            Text("Skip", comment: "Button that ends first-run setup without connecting a tracker.")
        }
        .accessibilityIdentifier("onboarding-skip")
    }

    private var languageButton: some View {
        LanguageButton(language: language, action: model.presentLanguage)
    }

    @ViewBuilder
    private var backButton: some View {
        if model.canGoBack {
            Button(action: model.goBack) {
                Label {
                    Text("Back", comment: "Button that returns to the previous first-run step.")
                } icon: {
                    Image(systemName: "chevron.backward")
                }
            }
            .accessibilityIdentifier("onboarding-back")
        }
    }

    @ViewBuilder
    private var skipOrCancelButton: some View {
        if model.isInstalling {
            Button(action: model.cancelInstall) {
                Text("Cancel", comment: "Button that stops the plugin install in progress during first-run setup.")
            }
            .accessibilityIdentifier("onboarding-cancel")
        } else {
            Button(action: model.skip) {
                Text("Skip", comment: "Button that ends first-run setup without installing a plugin.")
            }
            .accessibilityIdentifier("onboarding-skip")
        }
    }
}
