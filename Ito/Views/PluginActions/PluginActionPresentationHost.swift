import SwiftUI
import ito_runner

/// Terminal outcome card. Host wording states what is known; the plugin's own message is shown as data.
struct PluginActionResultBanner: View {
    let presentation: PluginActionResultPresentation
    let dismiss: () -> Void
    /// Offered for unsettled outcomes; re-reads server state. Nil hides the button.
    var checkStatus: (() -> Void)?
    /// Person-attested release of the hold an unconfirmed or started action left. Nil hides the button.
    var releaseAfterCheck: (() -> Void)?

    private var tint: Color {
        switch presentation.tone {
        case .success: return .green
        case .neutral: return .accentColor
        case .warning: return .orange
        case .error: return .red
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: presentation.symbolName).foregroundColor(tint).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(presentation.title).font(.headline)
                Text(presentation.explanation).font(.subheadline)
                if let message = presentation.pluginMessage {
                    Text(verbatim: message).font(.subheadline).foregroundColor(.secondary)
                }
                if presentation.suggestsStatusCheck, let checkStatus {
                    Button("Check Status", action: checkStatus).frame(minHeight: 44)
                }
                if presentation.offersCheckedRelease, let releaseAfterCheck {
                    Text("Only continue after you've looked at the server yourself. Ito can't tell whether this finished, and releasing it doesn't undo anything.",
                         comment: "Explains the button below; shown on a banner for a server request whose outcome Ito could not confirm.")
                        .font(.footnote).foregroundColor(.secondary)
                    Button(action: releaseAfterCheck) {
                        Text("I've Checked the Server",
                             comment: "Button. The person states they looked at the server themselves after an action whose outcome Ito could not confirm.")
                    }
                    .frame(minHeight: 44)
                }
            }
            Spacer(minLength: 0)
            Button(action: dismiss) {
                Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(Text("Dismiss"))
        }
        .padding(12)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}

/// Embeds plugin actions in any native screen (management, entry details, chapter lists). Forms,
/// confirmation, OAuth and host continuations are presented by the one root presenter that the shared
/// action service was composed with; this host only lists offered actions and reports outcomes.
struct PluginActionPresentationHost: View {
    @StateObject private var model: PluginActionPresentationViewModel
    private let compact: Bool

    init(viewModel: PluginActionPresentationViewModel, compact: Bool = false) {
        _model = StateObject(wrappedValue: viewModel)
        self.compact = compact
    }

    var body: some View {
        Group {
            if compact {
                compactMenu
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(model.actions, id: \.id) { action in
                        Button { Task { await model.invoke(action) } } label: {
                            HStack {
                                Text(verbatim: action.title)
                                Spacer()
                                if model.runningActionID == action.id { ProgressView() }
                            }
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        }
                        .disabled(!action.enabled || model.runningActionID != nil)
                    }
                    if model.loadFailed {
                        Button("Retry Loading Actions") { Task { await model.load() } }.frame(minHeight: 44)
                    }
                    if let result = model.result {
                        PluginActionResultBanner(presentation: result, dismiss: model.dismissResult,
                                                 releaseAfterCheck: releaseAction)
                    }
                }
            }
        }
        .task { await model.load() }
    }

    private var releaseAction: (() -> Void)? {
        guard model.canReleaseUnknownOutcome, !model.isReleasingOutcome else { return nil }
        return { Task { await model.acknowledgeUnknownOutcome() } }
    }

    private var compactMenu: some View {
        Menu {
            ForEach(model.actions, id: \.id) { action in
                Button(role: action.risk == .destructive ? .destructive : nil) {
                    Task { await model.invoke(action) }
                } label: {
                    Text(verbatim: action.title)
                }
                .disabled(!action.enabled || model.runningActionID != nil)
            }
        } label: {
            Image(systemName: "ellipsis.circle").frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel(Text("Actions"))
        .disabled(model.actions.isEmpty)
    }
}
