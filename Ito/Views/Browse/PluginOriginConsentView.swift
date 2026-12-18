import SwiftUI
import ito_runner

/// Connect to Server. Shows the exact canonical base, account label and capabilities being granted.
/// Connecting never turns on saved Sync topics; each topic still starts off until the user enables it.
struct PluginOriginConsentView: View {
    @StateObject private var model: PluginOriginConsentViewModel
    @State private var confirmingRevoke = false
    private let onFinished: () -> Void

    init(model: @autoclosure @escaping () -> PluginOriginConsentViewModel, onFinished: @escaping () -> Void) {
        _model = StateObject(wrappedValue: model())
        self.onFinished = onFinished
    }

    var body: some View {
        NavigationView {
            Form {
                switch model.state {
                case .loading, .connecting, .revoking:
                    Section { ProgressView() }
                case .review(let request, let status):
                    reviewSections(request: request, status: status)
                case .connected(let binding):
                    connectedSections(binding: binding)
                case .failed(let failure):
                    failureSection(failure)
                }
            }
            .navigationTitle(navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Not Now", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Dismisses the server connection review without connecting")) {
                        model.notNow()
                        onFinished()
                    }
                }
            }
            .onAppear { model.load() }
        }
        .navigationViewStyle(.stack)
    }

    private var navigationTitle: String {
        switch model.state {
        case .review(_, .identityChanged):
            return String(localized: "Review Server Change", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Title for reviewing a changed server address before connecting")
        case .connected:
            return String(localized: "Server Access", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Title for the current server connection status")
        default:
            return String(localized: "Connect to Server", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Title for connecting a plugin to its server")
        }
    }

    @ViewBuilder
    private func reviewSections(request: PluginOriginConsentRequest, status: PluginOriginConnectionStatus) -> some View {
        if case .identityChanged = status, let previous = model.previous {
            Section {
                PluginFactRow(String(localized: "Previous address", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Label for the server address before the change")) {
                    Text(previous.base.identity).textSelection(.enabled)
                }
                PluginFactRow(String(localized: "New address", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Label for the server address after the change")) {
                    Text(request.binding.base.identity).textSelection(.enabled)
                }
                if previous.hostChanged == false {
                    Label(String(localized: "Same host, different path. Review this as a new server.", bundle: AppLocalization.bundle, locale: AppLocalization.locale,
                                 comment: "Warning shown when only the path of a server address changed"),
                          systemImage: "exclamationmark.triangle")
                }
            }
        }
        if case .revoked = status {
            Section {
                Text(String(localized: "Server access is off. Review and connect again to use this server.", bundle: AppLocalization.bundle, locale: AppLocalization.locale,
                            comment: "Banner shown after server access was revoked"))
            }
        }
        Section {
            PluginFactRow(String(localized: "Server", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Label for the server address being connected")) {
                Text(request.binding.base.identity).textSelection(.enabled)
            }
            if let account = request.accountLabel {
                PluginFactRow(String(localized: "Account", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Label for the account on the server")) {
                    Text(account)
                }
            }
            PluginFactRow(String(localized: "Security", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Label for the connection security status")) {
                Text(security(for: request))
            }
        }
        Section(String(localized: "Ito will be able to", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Section header listing the capabilities granted by connecting")) {
            ForEach(capabilities(for: request.uses), id: \.self) { capability in
                Text(capability)
            }
            Text(String(localized: "Connecting never turns on saved Sync choices.", bundle: AppLocalization.bundle, locale: AppLocalization.locale,
                        comment: "Caption clarifying that connecting does not enable any previously saved Sync topics"))
                .font(.footnote).foregroundStyle(.secondary)
        }
        if request.requiresInsecureAcknowledgment {
            Section {
                Label(String(localized: "This connection isn't encrypted. Anyone on the network path can read it.", bundle: AppLocalization.bundle, locale: AppLocalization.locale,
                             comment: "Warning shown before connecting over plain HTTP"),
                      systemImage: "exclamationmark.triangle")
                Toggle(String(localized: "I understand this connection isn't encrypted", bundle: AppLocalization.bundle, locale: AppLocalization.locale,
                              comment: "Acknowledgment toggle that must be on before connecting over plain HTTP"),
                       isOn: $model.acknowledgesInsecureHTTP)
            }
        }
        Section {
            Button(String(localized: "Connect", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Button that grants the reviewed server connection")) {
                Task {
                    await model.connect()
                    if case .connected = model.state { onFinished() }
                }
            }
            .disabled(!model.canConnect)
            .frame(minHeight: 44)
        } footer: {
            Text(String(localized: "Connect does not grant the system Local Network permission. iOS asks for that separately.", bundle: AppLocalization.bundle, locale: AppLocalization.locale,
                        comment: "Footer explaining that the connection does not grant the system local network permission"))
        }
    }

    @ViewBuilder
    private func connectedSections(binding: PluginOriginBinding) -> some View {
        Section {
            PluginFactRow(String(localized: "Server", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Label for the server address being connected")) {
                Text(binding.base.identity).textSelection(.enabled)
            }
            PluginFactRow(String(localized: "Security", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Label for the connection security status")) {
                Text(binding.base.scheme == "https"
                     ? String(localized: "HTTPS · encrypted", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Connection security status for an HTTPS server")
                     : String(localized: "HTTP · not encrypted", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Connection security status for a plain HTTP server"))
            }
        }
        Section {
            Button(String(localized: "Revoke Access…", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Destructive button that revokes server access; opens a confirmation"),
                   role: .destructive) {
                confirmingRevoke = true
            }
            .frame(minHeight: 44)
            .confirmationDialog(
                String(localized: "Revoke access to this server?", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Title of the confirmation before revoking server access"),
                isPresented: $confirmingRevoke, titleVisibility: .visible
            ) {
                Button(String(localized: "Revoke Access", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Destructive confirmation button that revokes server access"),
                       role: .destructive) {
                    Task { await model.revoke() }
                }
                Button(String(localized: "Cancel", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Dismisses a confirmation without revoking"), role: .cancel) {}
            } message: {
                Text(String(localized: "Waiting changes are discarded.", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Confirmation detail: revoking access discards unsent sync changes"))
            }
        } footer: {
            Text(String(localized: "Waiting changes are discarded.", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Footer explaining that revoking access discards unsent sync changes"))
        }
    }

    @ViewBuilder
    private func failureSection(_ failure: PluginOriginConsentFailure) -> some View {
        Section {
            Text(message(for: failure))
            Button(String(localized: "Try Again", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Button that reloads the server connection status after an error")) {
                model.load()
            }
            .frame(minHeight: 44)
        }
    }

    private func security(for request: PluginOriginConsentRequest) -> String {
        request.binding.base.scheme == "https"
            ? String(localized: "HTTPS · encrypted", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Connection security status for an HTTPS server")
            : String(localized: "HTTP · not encrypted", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Connection security status for a plain HTTP server")
    }

    private func capabilities(for uses: Set<OriginUse>) -> [String] {
        // Stable order so the list does not reshuffle between loads.
        var rows: [String] = []
        if uses.contains(.pages) { rows.append(String(localized: "Show management pages", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Capability: browse this server's management pages")) }
        if uses.contains(.actions) { rows.append(String(localized: "Run server actions", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Capability: run actions on this server")) }
        if uses.contains(.images) { rows.append(String(localized: "Load images from this server", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Capability: load images served by this server")) }
        if uses.contains(.linkHandling) { rows.append(String(localized: "Open links to this server", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Capability: open links that point to this server")) }
        if uses.contains(.signIn) { rows.append(String(localized: "Sign in to this server", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Capability: sign in to this server")) }
        if uses.contains(.sync) {
            rows.append(String(localized: "Sync library and progress. Only topics you turn on are synced; all start off.", bundle: AppLocalization.bundle, locale: AppLocalization.locale,
                               comment: "Capability: sync, with the note that every topic starts off until turned on"))
        }
        return rows
    }

    private func message(for failure: PluginOriginConsentFailure) -> String {
        switch failure {
        case .dismissed:
            return String(localized: "Not connected.", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Message after the user dismissed the connection review")
        case .consentRequired:
            return String(localized: "Server access is off. Review and connect again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Message when server access is off and must be reviewed again")
        case .staleBinding:
            return String(localized: "The server or account changed. Review the connection again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Message when the server or account changed while reviewing a connection")
        case .insecureTransport:
            return String(localized: "Acknowledge that this connection isn't encrypted to connect.", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Message when an unencrypted connection was not acknowledged")
        case .cleanupPending:
            return String(localized: "Finishing cleanup for the previous account. Try again shortly.", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Message while cleanup from a previous account is still running")
        case .invalidDeclaration, .invalidURL:
            return String(localized: "This plugin's server settings can't be used.", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Message when the plugin declares server settings Ito cannot use")
        case .unknown:
            return String(localized: "Ito couldn't check this server connection.", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Generic message when the server connection status can't be read")
        }
    }
}

/// A small caption above its value. It wraps at every Dynamic Type size, unlike a two-column row, and
/// replaces `LabeledContent`, which needs iOS 16.
struct PluginFactRow<Value: View>: View {
    private let title: String
    private let value: Value

    init(_ title: String, @ViewBuilder value: () -> Value) {
        self.title = title
        self.value = value()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.footnote)
                .foregroundStyle(.secondary)
            value
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
