import SwiftUI

/// The Choose a Plugin step: the plugin list in all its states, with its primary button.
struct ChoosePluginStepView: View {
    @ObservedObject var model: OnboardingFlowModel
    let layout: OnboardingLayout
    /// In the trailing pane of the wide layout, which has no Welcome step before this one.
    let isWide: Bool
    @AccessibilityFocusState private var failureFocused: Bool

    private static let sourceHost = "atiinlabs.github.io/sources"

    var body: some View {
        OnboardingStepScaffold(layout: layout) {
            content
        } primary: {
            primaryButton
        } footnote: {
            footnote
        }
        .onAppear {
            if isWide { model.continueFromWelcome() }
            model.loadPluginsIfNeeded()
        }
        .onChange(of: model.failure?.packageID) { packageID in
            if packageID != nil { failureFocused = true }
        }
    }

    // MARK: Content

    private var content: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Choose a Plugin")
                    .font((isWide ? Font.title : Font.largeTitle).weight(.bold))
                    .accessibilityAddTraits(.isHeader)
                intro
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 8) {
                Text("From AtiinLabs", comment: "Header above the list of plugins published by AtiinLabs, the makers of Ito.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                    .padding(.leading, 4)
                    .accessibilityAddTraits(.isHeader)
                stateContent
            }
        }
    }

    private var intro: Text {
        if isWide {
            return Text("Ito’s own plugins connect to a reading server you run. Pick one, or skip and add sources later.")
        }
        return Text("Ito’s own plugins connect to a reading server you run. Pick one to set up now, or skip. You can add more sources later in Browse.")
    }

    @ViewBuilder
    private var stateContent: some View {
        switch model.chooseState {
        case .loading:
            loadingList
        case .loaded:
            VStack(alignment: .leading, spacing: 12) {
                list
                serverNote
            }
        case .offline:
            message(
                title: Text("You’re Offline"),
                detail: Text("Connect to the internet to see the AtiinLabs plugins, or skip and add them later from Browse."),
                showsRetry: true
            )
        case .loadFailed:
            message(
                title: Text("Couldn’t Load the Plugin List"),
                detail: Text("Try again, or skip and add plugins later from Browse."),
                showsRetry: true
            )
        case .empty:
            message(
                title: Text("No Plugins Available"),
                detail: Text("None of the AtiinLabs plugins work with this version of Ito. You can add other sources later in Browse."),
                showsRetry: false
            )
        }
    }

    private var list: some View {
        let rows = model.rows
        return VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                if index > 0 {
                    Divider().padding(.leading, 58)
                }
                PluginChoiceRow(
                    row: row,
                    repositoryURL: OnboardingFlowModel.repositoryURL,
                    isSelected: model.selectedPackageID == row.id,
                    isLocked: model.isInstalling && model.selectedPackageID != row.id,
                    action: { model.select(packageID: row.id) }
                )
                .disabled(model.isInstalling)
                if let failure = model.failure, failure.packageID == row.id {
                    failureLine(name: failure.name, cause: failure.cause)
                }
            }
        }
        .padding(.horizontal, 14)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func failureLine(name: String, cause: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Label {
                Text("Couldn’t install \(name).")
                    .fontWeight(.semibold)
            } icon: {
                Image(systemName: "exclamationmark.circle.fill")
            }
            if let cause {
                Text(verbatim: cause)
            }
        }
        .font(.footnote)
        .foregroundStyle(Color(.systemRed))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 58)
        .padding(.bottom, 10)
        .accessibilityElement(children: .combine)
        .accessibilityFocused($failureFocused)
        .accessibilityIdentifier("onboarding-install-failure")
    }

    private var loadingList: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 0) {
                ForEach(0..<3, id: \.self) { index in
                    if index > 0 {
                        Divider().padding(.leading, 58)
                    }
                    placeholderRow
                }
            }
            .padding(.horizontal, 14)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .redacted(reason: .placeholder)

            Text("Loading plugins…")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.leading, 4)
        }
        // The placeholders are not content; "Loading plugins" is announced once when loading starts.
        .accessibilityHidden(true)
    }

    private var placeholderRow: some View {
        HStack(spacing: 14) {
            RoundedRectangle(cornerRadius: 9).frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "Plugin name").font(.headline)
                Text(verbatim: "Plugin summary text").font(.subheadline)
            }
            Spacer()
        }
        .padding(.vertical, 10)
    }

    private var serverNote: some View {
        Group {
            if isWide {
                Text("Ito doesn’t contact a server before you add its address.")
            } else {
                Text("Server plugins ask for your server’s address after installing. Ito doesn’t contact it before then.")
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
    }

    private func message(title: Text, detail: Text, showsRetry: Bool) -> some View {
        VStack(spacing: 10) {
            title
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            detail
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if showsRetry {
                Button {
                    model.reloadPlugins()
                } label: {
                    Text("Try Again")
                        .font(.headline)
                        .frame(minHeight: 44)
                }
                .accessibilityIdentifier("onboarding-reload")
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 32)
    }

    // MARK: Actions

    private var primaryButton: some View {
        OnboardingPrimaryButton(isEnabled: model.choosePrimary != .chooseDisabled) {
            model.performChoosePrimary()
        } label: {
            switch model.choosePrimary {
            case .chooseDisabled:
                Text("Install", comment: "Button that installs the chosen plugin. Disabled until a plugin is chosen.")
            case .install(let name):
                Text("Install \(name)", comment: "Button that installs the chosen plugin. The placeholder is the plugin's name.")
            case .installing(let name):
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Installing \(name)…", comment: "Label of the install button while the chosen plugin downloads. The placeholder is the plugin's name.")
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.updatesFrequently)
            case .tryAgain:
                Text("Try Again", comment: "Button that retries a plugin install that failed.")
            case .continueWithInstalled, .finish:
                Text("Continue", comment: "Button that goes on to the next step.")
            }
        }
        .accessibilityIdentifier("onboarding-primary")
    }

    @ViewBuilder
    private var footnote: some View {
        switch model.chooseFootnote {
        case .source:
            OnboardingFootnote(Text("From \(Self.sourceHost)", comment: "Footnote under the install button naming where the plugin comes from. The placeholder is a web address."))
        case .chooseOrSkip:
            OnboardingFootnote(Text("Choose a plugin, or tap Skip."))
        case .cancelStopsDownload:
            OnboardingFootnote(Text("Cancel stops the download; nothing is installed."))
        case .anotherOrSkip:
            OnboardingFootnote(Text("Or choose another plugin, or tap Skip."))
        case .skipAndAddLater:
            OnboardingFootnote(Text("You can skip this and add plugins later."))
        case .finishWithoutPlugin:
            OnboardingFootnote(Text("Continue finishes setup without a plugin."))
        }
    }
}
