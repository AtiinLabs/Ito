import SwiftUI

/// The Connect a Tracker step: sign in to the trackers Ito syncs progress with, or skip.
///
/// Sign-in, the token sheet and failure messages are the same as in Settings › Trackers: this step drives the
/// Settings view model and only lays the trackers out as onboarding rows. Signing out stays in Settings.
struct TrackersStepView: View {
    @ObservedObject var model: OnboardingFlowModel
    @ObservedObject var trackers: TrackerSettingsViewModel
    let layout: OnboardingLayout
    let isWide: Bool

    private var hasConnectedTracker: Bool {
        trackers.providers.contains { $0.credentialState == .ready && $0.isAuthenticated }
    }

    var body: some View {
        OnboardingStepScaffold(layout: layout) {
            content
        } primary: {
            OnboardingPrimaryButton(isEnabled: hasConnectedTracker, action: model.finishTrackerStep) {
                Text("Continue", comment: "Button that finishes first-run setup after connecting a tracker.")
            }
            .accessibilityIdentifier("onboarding-trackers-continue")
        } footnote: {
            OnboardingFootnote(footnote)
        }
        .onAppear(perform: trackers.refreshAuthoritativeState)
        .sheet(item: $trackers.signInSheetProvider) { provider in
            TrackerTokenSignInSheet(provider: provider) { token in
                trackers.signIn(providerID: provider.identifier, token: token)
            }
        }
    }

    private var footnote: Text {
        hasConnectedTracker
            ? Text("You can add or remove trackers later in Settings › Trackers.", comment: "Footnote on the first-run tracker step once a tracker is connected.")
            : Text("Connect a tracker, or tap Skip.", comment: "Footnote on the first-run tracker step while no tracker is connected.")
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Connect a Tracker", comment: "Title of the first-run step where the person signs in to tracking services.")
                    .font((isWide ? Font.title : Font.largeTitle).weight(.bold))
                    .accessibilityAddTraits(.isHeader)
                Text(
                    "Sign in so Ito can update your progress as you read and watch. Automatic updates only move progress forward and never delete entries.",
                    comment: "Explanation on the first-run tracker step."
                )
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(spacing: 0) {
                ForEach(Array(trackers.providers.enumerated()), id: \.element.id) { index, provider in
                    if index > 0 {
                        Divider()
                    }
                    TrackerOnboardingRow(provider: provider, trackers: trackers)
                }
            }
            .padding(.horizontal, 14)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }
}

/// One tracker: its name and state, with the sign-in action it supports.
private struct TrackerOnboardingRow: View {
    let provider: TrackerProviderPresentation
    @ObservedObject var trackers: TrackerSettingsViewModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var isOperating: Bool {
        trackers.operatingProviderID == provider.identifier && trackers.operationKind == .authentication
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 8) {
                        summary
                        action
                    }
                } else {
                    HStack(spacing: 12) {
                        summary
                        Spacer(minLength: 8)
                        action
                    }
                }
            }
            if provider.credentialState == .ready, !provider.isAuthenticated,
               provider.supportsOAuthAuthentication, provider.tokenCreationURL != nil {
                Button {
                    trackers.presentTokenSignIn(providerID: provider.identifier)
                } label: {
                    Text("Use a Personal Access Token")
                        .font(.footnote)
                }
                .disabled(trackers.isAuthenticationOperationActive)
                .accessibilityIdentifier("onboarding-tracker-token-\(provider.identifier)")
            }
            if let failure = trackers.failure(for: provider.identifier) {
                Label {
                    Text(verbatim: failure.message)
                } icon: {
                    Image(systemName: "exclamationmark.circle.fill")
                }
                .font(.footnote)
                .foregroundStyle(.red)
            }
        }
        .padding(.vertical, 12)
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 2) {
            // Tracker names are product names and stay as they are.
            Text(verbatim: provider.name)
                .font(.headline)
            status
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        // On the name and status only: on the row it would replace the identifiers of the row's buttons.
        .accessibilityIdentifier("onboarding-tracker-\(provider.identifier)")
    }

    @ViewBuilder
    private var status: some View {
        switch provider.credentialState {
        case .loading:
            Text("Checking saved credentials…")
        case .deferred:
            Text("Saved credentials will be checked when protected data is available.")
        case .unavailable:
            Text("Saved credentials are currently unavailable.")
        case .ready where provider.isAuthenticated:
            if let username = provider.username {
                Text("Logged in as \(username)")
            } else {
                Text("Logged in")
            }
        case .ready:
            Text("Not connected", comment: "Status of a tracker the person has not signed in to, on the first-run tracker step.")
        }
    }

    @ViewBuilder
    private var action: some View {
        if isOperating {
            ProgressView()
        } else if provider.credentialState == .ready, provider.isAuthenticated {
            Image(systemName: "checkmark.circle.fill")
                .font(.title3)
                .foregroundStyle(Color.accentColor)
                .accessibilityLabel(Text("Connected", comment: "Accessibility label for a connected tracker on the first-run tracker step."))
        } else if provider.credentialState == .ready, provider.supportsOAuthAuthentication {
            signInButton { trackers.authenticate(providerID: provider.identifier) }
        } else if provider.credentialState == .ready || provider.credentialState == .unavailable,
                  !provider.supportsOAuthAuthentication, provider.tokenCreationURL != nil {
            // Token-only trackers sign in with a token, also when saved credentials can't be read (as in Settings).
            signInButton { trackers.presentTokenSignIn(providerID: provider.identifier) }
        }
    }

    private func signInButton(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text("Sign In", comment: "Button that signs in to a tracker on the first-run tracker step.")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(trackers.isAuthenticationOperationActive)
        .accessibilityIdentifier("onboarding-tracker-sign-in-\(provider.identifier)")
    }
}
