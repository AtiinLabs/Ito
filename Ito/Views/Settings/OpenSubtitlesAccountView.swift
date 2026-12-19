import SwiftUI

/// OpenSubtitles sign-in for the built-in provider. Credentials are checked with OpenSubtitles before they reach the Keychain.
struct OpenSubtitlesAccountView: View {
    @StateObject private var viewModel: OpenSubtitlesAccountViewModel

    init(credentials: any OpenSubtitlesCredentialStoring, verifier: any OpenSubtitlesSignInVerifying) {
        _viewModel = StateObject(wrappedValue: OpenSubtitlesAccountViewModel(
            credentials: credentials,
            verifier: verifier
        ))
    }

    var body: some View {
        Form {
            if viewModel.isSignedIn {
                Section {
                    HStack {
                        Text("Status", comment: "Label for the OpenSubtitles sign-in status row")
                        Spacer()
                        Text("Signed in", comment: "OpenSubtitles status when the account is saved")
                            .foregroundStyle(.secondary)
                    }
                    Button(role: .destructive) {
                        Task { await viewModel.signOut() }
                    } label: {
                        Text("Sign Out", comment: "Button that removes the saved OpenSubtitles account")
                    }
                    .disabled(viewModel.isBusy)
                    .accessibilityIdentifier("openSubtitles.signOut")
                }
            } else {
                Section {
                    TextField(
                        String(localized: "Username", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Placeholder for the OpenSubtitles username field"),
                        text: $viewModel.usernameDraft
                    )
                    .textContentType(.username)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .accessibilityIdentifier("openSubtitles.username")
                    SecureField(
                        String(localized: "Password", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Placeholder for the OpenSubtitles password field"),
                        text: $viewModel.passwordDraft
                    )
                    .textContentType(.password)
                    .accessibilityIdentifier("openSubtitles.password")
                    Button {
                        Task { await viewModel.signIn() }
                    } label: {
                        HStack {
                            Text("Sign In", comment: "Button that checks OpenSubtitles credentials and saves them")
                            if viewModel.isBusy {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(!viewModel.canSignIn)
                    .accessibilityIdentifier("openSubtitles.signIn")
                } footer: {
                    Text(
                        "Your password is checked with OpenSubtitles and then stored in the Keychain on this device.",
                        comment: "Footer explaining how OpenSubtitles credentials are checked and stored"
                    )
                }
            }

            if let failure = viewModel.failure {
                Section {
                    Text(message(for: failure))
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("openSubtitles.error")
                }
            }
        }
        .navigationTitle(Text(verbatim: SubtitleProviderID.opensubtitles.displayName))
        .task { await viewModel.load() }
    }

    private func message(for failure: OpenSubtitlesAccountViewModel.Failure) -> String {
        switch failure {
        case .invalidCredentials:
            return String(
                localized: "Invalid username or password.",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "Error when OpenSubtitles rejects the username or password"
            )
        case .signInUnavailable:
            return String(
                localized: "OpenSubtitles couldn't be reached. Try again.",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "Error when the OpenSubtitles sign-in request fails for a temporary reason"
            )
        case .keychainUnavailable:
            return String(
                localized: "The account couldn't be read from the Keychain. Unlock your device and try again.",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "Error when the OpenSubtitles account cannot be read from the Keychain"
            )
        case .saveFailed:
            return String(
                localized: "The account couldn't be saved. Try again.",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "Error when the OpenSubtitles account cannot be saved to the Keychain"
            )
        case .removeFailed:
            return String(
                localized: "The account couldn't be removed. Try again.",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "Error when the OpenSubtitles account cannot be removed from the Keychain"
            )
        }
    }
}
