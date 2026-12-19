import SwiftUI

/// Key entry for one subtitle provider (mockup f05). Keys live in the Keychain and never leave the device except to the provider.
struct SubtitleProviderAccountView: View {
    @StateObject private var viewModel: SubtitleProviderAccountViewModel

    init(provider: SubtitleProviderID, keys: any SubtitleProviderKeyStoring) {
        _viewModel = StateObject(wrappedValue: SubtitleProviderAccountViewModel(provider: provider, keys: keys))
    }

    var body: some View {
        Form {
            Section {
                HStack {
                    Text("Status", comment: "Subtitle provider key status row title")
                    Spacer()
                    Text(statusText)
                        .foregroundColor(.secondary)
                        .accessibilityIdentifier("subtitleProviderStatus")
                }
                .frame(minHeight: 44)
            }

            Section {
                SecureField(keyPlaceholder, text: $viewModel.keyDraft)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                    .accessibilityIdentifier("subtitleProviderKeyField")
                    .frame(minHeight: 44)

                Button {
                    Task { await viewModel.save() }
                } label: {
                    Text("Save Key", comment: "Button that saves a subtitle provider API key")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .disabled(viewModel.keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || viewModel.isBusy)
                .accessibilityIdentifier("subtitleProviderSaveKey")
            } footer: {
                Text(
                    "Keys are stored in the Keychain on this device and are never included in backups.",
                    comment: "Footer explaining where subtitle provider keys are stored"
                )
            }

            if viewModel.isConnected {
                Section {
                    Button(role: .destructive) {
                        Task { await viewModel.remove() }
                    } label: {
                        Text("Remove Key", comment: "Button that removes a saved subtitle provider API key")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .disabled(viewModel.isBusy)
                    .accessibilityIdentifier("subtitleProviderRemoveKey")
                }
            }

            if let failure = viewModel.failure {
                Section {
                    Text(message(for: failure))
                        .accessibilityIdentifier("subtitleProviderFailure")
                }
            }
        }
        .navigationTitle(viewModel.displayName)
        .task { await viewModel.load() }
    }

    private var statusText: String {
        viewModel.isConnected
            ? String(localized: "Key Saved", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitle provider status when an API key is saved")
            : String(localized: "No Key Saved", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitle provider status when no API key is saved")
    }

    private var keyPlaceholder: String {
        String(localized: "API key", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Placeholder for a subtitle provider API key field")
    }

    private func message(for failure: SubtitleProviderAccountViewModel.Failure) -> String {
        switch failure {
        case .keychainUnavailable:
            return String(
                localized: "The key couldn't be read from the Keychain. Unlock your device and try again.",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "Error when a subtitle provider key cannot be read from the Keychain"
            )
        case .saveFailed:
            return String(
                localized: "The key couldn't be saved. Try again.",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "Error when a subtitle provider key cannot be saved"
            )
        case .removeFailed:
            return String(
                localized: "The key couldn't be removed. Try again.",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "Error when a subtitle provider key cannot be removed"
            )
        }
    }
}
