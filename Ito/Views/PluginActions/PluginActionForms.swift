import SwiftUI
import UIKit
import ito_runner

/// Names the server a form acts on. Plugin text is data and is shown verbatim.
struct PluginActionServerHeader: View {
    let title: String
    let address: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "server.rack")
                .foregroundColor(.accentColor)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.caption).foregroundColor(.secondary).textCase(.uppercase)
                Text(verbatim: address).font(.subheadline.weight(.semibold))
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

struct PluginActionInputForm: View {
    let request: PluginActionNativePresenter.InputsRequest
    @State private var draft: PluginActionInputDraft
    @State private var attemptedSubmit = false
    @State private var confirmingDiscard = false

    init(request: PluginActionNativePresenter.InputsRequest) {
        self.request = request
        _draft = State(initialValue: PluginActionInputDraft(action: request.action))
    }

    var body: some View {
        NavigationView {
            Form {
                Section { PluginActionServerHeader(title: String(localized: "On this server", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                                                   address: request.scope.approvedBaseURL.absoluteString) }
                if let subtitle = request.action.subtitle {
                    Section { Text(verbatim: subtitle).font(.footnote).foregroundColor(.secondary) }
                }
                if !draft.isSupported {
                    Section {
                        Label("This action needs a kind of input Ito can't show, so it can't run.", systemImage: "xmark.octagon")
                            .foregroundColor(.red)
                    }
                }
                let issues = draft.issues()
                ForEach(Array(request.action.inputs.enumerated()), id: \.offset) { _, input in
                    control(for: input, issues: issues)
                }
            }
            .navigationTitle(Text(verbatim: request.action.title))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { cancel() }.frame(minWidth: 44, minHeight: 44)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Continue") { submit() }
                        .disabled(!draft.isSupported)
                        .frame(minWidth: 44, minHeight: 44)
                }
            }
            .confirmationDialog("Discard your changes?", isPresented: $confirmingDiscard, titleVisibility: .visible) {
                Button("Discard Changes", role: .destructive) { request.complete(.failure(PluginActionFailure.cancelled)) }
                Button("Keep Editing", role: .cancel) {}
            } message: {
                Text("Nothing has been sent to the server.")
            }
        }
        .navigationViewStyle(.stack)
        .interactiveDismissDisabled()
    }

    private static func contentType(for kind: CredentialKind) -> UITextContentType? {
        switch kind {
        case .password: return .password
        case .username: return .username
        case .token, .unknown: return nil
        }
    }

    private func cancel() {
        if draft.isDirty { confirmingDiscard = true } else { request.complete(.failure(PluginActionFailure.cancelled)) }
    }

    private func submit() {
        guard let submission = draft.submission() else {
            attemptedSubmit = true
            return
        }
        request.complete(.success(submission))
    }

    @ViewBuilder
    private func control(for input: ActionInput, issues: [String: PluginActionInputDraft.Issue]) -> some View {
        switch input {
        case .text(let id, let title, let placeholder):
            Section {
                TextField(placeholder ?? title, text: Binding(
                    get: { draft.text(for: id) },
                    set: { draft.set(.text($0), for: id) }))
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                    .frame(minHeight: 44)
            } header: { Text(verbatim: title) }
        case .toggle(let id, let title, let defaultValue):
            Section {
                Toggle(isOn: Binding(
                    get: { draft.toggle(for: id, default: defaultValue) },
                    set: { draft.set(.toggle($0), for: id) })) { Text(verbatim: title) }
                    .frame(minHeight: 44)
            }
        case .choice(let id, let title, let options, let defaultValue):
            Section {
                Picker(selection: Binding<String?>(
                    get: { draft.choice(for: id, default: defaultValue) },
                    set: { if let value = $0 { draft.set(.choice(value), for: id) } }),
                       label: Text(verbatim: title)) {
                    if draft.choice(for: id, default: defaultValue) == nil {
                        Text("Not set").tag(String?.none)
                    }
                    ForEach(options, id: \.value) { option in
                        Text(verbatim: option.label).tag(Optional(option.value))
                    }
                }
                .frame(minHeight: 44)
            }
        case .number(let id, let title, _, _, _, let defaultValue):
            Section {
                TextField(defaultValue.map { String($0) } ?? title, text: Binding(
                    get: { draft.text(for: id) },
                    set: { text in
                        if text.isEmpty { draft.untouch(id) } else { draft.set(.number(text), for: id) }
                    }))
                    .keyboardType(.decimalPad)
                    .frame(minHeight: 44)
                if let issue = issues[id], attemptedSubmit || !draft.text(for: id).isEmpty {
                    issueText(issue)
                }
            } header: { Text(verbatim: title) }
        case .secret(let id, let title, let kind, let required):
            Section {
                SecureField(title, text: Binding(
                    get: { draft.text(for: id) },
                    set: { text in
                        if text.isEmpty { draft.untouch(id) } else { draft.set(.secret(text), for: id) }
                    }))
                    .textContentType(Self.contentType(for: kind))
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                    .frame(minHeight: 44)
                if attemptedSubmit, let issue = issues[id] { issueText(issue) }
            } header: {
                Text(verbatim: title)
            } footer: {
                if required { Text("Required") }
            }
        case .multiSelect(let id, let title, let options, let defaults):
            Section {
                ForEach(options, id: \.value) { option in
                    let selected = draft.selection(for: id, default: defaults)
                    Button {
                        var next = selected
                        if next.contains(option.value) { next.remove(option.value) } else { next.insert(option.value) }
                        draft.set(.multiSelect(next), for: id)
                    } label: {
                        HStack {
                            Text(verbatim: option.label).foregroundColor(.primary)
                            Spacer()
                            if selected.contains(option.value) {
                                Image(systemName: "checkmark").foregroundColor(.accentColor)
                            }
                        }
                        .frame(minHeight: 44)
                    }
                    .accessibilityAddTraits(selected.contains(option.value) ? .isSelected : [])
                }
            } header: { Text(verbatim: title) }
        case .file(let id, let title, _):
            Section {
                Button {
                    draft.setFile(id, included: !draft.includesFile(id))
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "doc").foregroundColor(.accentColor)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: title).foregroundColor(.primary)
                            Group {
                                if draft.includesFile(id) {
                                    Text("Files opens when you continue.")
                                } else {
                                    Text("Choose a file from Files after you continue.")
                                }
                            }
                            .font(.footnote).foregroundColor(.secondary)
                        }
                        Spacer()
                        Image(systemName: draft.includesFile(id) ? "checkmark.circle.fill" : "circle")
                            .foregroundColor(draft.includesFile(id) ? .accentColor : .secondary)
                    }
                    .frame(minHeight: 44)
                }
                .accessibilityAddTraits(draft.includesFile(id) ? .isSelected : [])
            } header: { Text(verbatim: title) }
        case .unknown:
            EmptyView()
        }
    }

    private func issueText(_ issue: PluginActionInputDraft.Issue) -> some View {
        let message: String
        switch issue {
        case .required: message = String(localized: "This is required.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .notANumber: message = String(localized: "Enter a number.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .outOfRange: message = String(localized: "Outside the allowed range.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .invalidPrecision: message = String(localized: "Doesn't match the allowed steps.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .invalidOption: message = String(localized: "Choose one of the offered options.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        }
        return Label(message, systemImage: "exclamationmark.circle").font(.footnote).foregroundColor(.red)
    }
}

/// Manual secure paste of the provider's return address. The authorization page opens in the browser;
/// the pasted address is masked, never read from the clipboard automatically, and never echoed.
struct PluginActionOAuthForm: View {
    let prompt: PluginActionNativePresenter.OAuthPrompt
    @Environment(\.openURL) private var openURL
    @State private var callback = ""
    @State private var mismatch = false

    private var providerHost: String? {
        URL(string: prompt.request.authorizationUrl.exposeSecret())?.host
    }

    private var canCapture: Bool {
        if case .unknown = prompt.request.callback { return false }
        return true
    }

    var body: some View {
        NavigationView {
            Form {
                Section { PluginActionServerHeader(title: String(localized: "Signing in through", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                                                   address: prompt.scope.approvedBaseURL.absoluteString) }
                if canCapture {
                    Section {
                        Button {
                            if let url = URL(string: prompt.request.authorizationUrl.exposeSecret()),
                               url.scheme?.lowercased() == "https" {
                                openURL(url)
                            }
                        } label: {
                            Label("Open Authorization Page", systemImage: "safari").frame(minHeight: 44)
                        }
                        if let providerHost {
                            Text(verbatim: providerHost).font(.footnote).foregroundColor(.secondary)
                        }
                    } footer: {
                        Text("After you approve, copy the complete return address from the browser and paste it below.")
                    }
                    Section {
                        SecureField("Return address", text: $callback)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                            .frame(minHeight: 44)
                        if mismatch {
                            Label("That doesn't look like this provider's return address.", systemImage: "exclamationmark.circle")
                                .font(.footnote).foregroundColor(.red)
                        }
                    } footer: {
                        Text("Ito never reads the clipboard on its own. The pasted address isn't shown or saved.")
                    }
                } else {
                    Section {
                        Label("This source can't capture this provider's return address. Finish signing in on the server's own web page, then check the account status here.",
                              systemImage: "xmark.octagon")
                            .foregroundColor(.red)
                    }
                }
            }
            .navigationTitle(Text("Sign In"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { prompt.complete(.failure(PluginActionFailure.cancelled)) }
                        .frame(minWidth: 44, minHeight: 44)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Continue") { submit() }
                        .disabled(!canCapture || callback.isEmpty)
                        .frame(minWidth: 44, minHeight: 44)
                }
            }
        }
        .navigationViewStyle(.stack)
        .interactiveDismissDisabled()
    }

    private func submit() {
        guard Self.matches(callback, target: prompt.request.callback) else {
            mismatch = true
            return
        }
        prompt.complete(.success(SecretValue(callback)))
    }

    /// Cheap local screen so an obviously wrong paste is caught; the backend performs the exact validation.
    static func matches(_ value: String, target: CallbackTarget) -> Bool {
        guard value.utf8.count <= 16 * 1_024, let url = URL(string: value) else { return false }
        switch target {
        case .https(let origin, let path):
            return url.scheme?.lowercased() == "https" && value.lowercased().hasPrefix((origin + path).lowercased())
        case .customScheme(let scheme, let host, let path):
            guard url.scheme?.lowercased() == scheme.lowercased() else { return false }
            if let host, url.host?.lowercased() != host.lowercased() { return false }
            return path.isEmpty || url.path == path
        case .unknown:
            return false
        }
    }
}

/// Host-owned screen around the system share/save activity for an export file. The disclosure is always
/// shown: the file is a temporary export, not an Ito backup, and sharing it is not proof that the server
/// keeps a copy. Completion is reported only when the activity actually finishes, and only when the user
/// closes this screen; closing without completing reports `false`.
struct PluginActionShareSheet: View {
    let prompt: PluginActionNativePresenter.SharePrompt
    @State private var sharing = false
    @State private var saving = false
    @State private var finished = false

    var body: some View {
        NavigationView {
            Form {
                Section { PluginActionServerHeader(title: String(localized: "Export from", bundle: AppLocalization.bundle, locale: AppLocalization.locale),
                                                   address: prompt.scope.approvedBaseURL.absoluteString) }
                Section {
                    Label("Export file ready", systemImage: "doc").font(.headline).frame(minHeight: 44)
                    if finished {
                        Label("Shared or saved from this iPhone.", systemImage: "checkmark.circle.fill")
                            .foregroundColor(.green)
                    } else {
                        Button { sharing = true } label: {
                            Label("Share…", systemImage: "square.and.arrow.up").frame(minHeight: 44)
                        }
                        .disabled(sharing || saving)
                        Button { saving = true } label: {
                            Label("Save to Files…", systemImage: "folder").frame(minHeight: 44)
                        }
                        .disabled(sharing || saving)
                    }
                } footer: {
                    Text("This is a temporary export file, not an Ito backup. Sharing or saving it doesn't show that the server keeps a copy. Ito removes its temporary copy when you close this screen.")
                }
            }
            .navigationTitle(Text("Export"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Group {
                        if finished {
                            Button("Done") { prompt.complete(.success(true)) }
                        } else {
                            Button("Close") { prompt.complete(.success(false)) }
                        }
                    }
                    .frame(minWidth: 44, minHeight: 44)
                }
            }
            .sheet(isPresented: $sharing) {
                PluginActionActivityView(url: prompt.url) { completed in
                    sharing = false
                    if completed { finished = true }
                }
            }
            .sheet(isPresented: $saving) {
                PluginActionExportPicker(url: prompt.url) { completed in
                    saving = false
                    if completed { finished = true }
                }
            }
        }
        .navigationViewStyle(.stack)
        .interactiveDismissDisabled()
    }
}

private struct PluginActionActivityView: UIViewControllerRepresentable {
    let url: URL
    let completion: (Bool) -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, completed, _, _ in
            Task { @MainActor in completion(completed) }
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// System "Save to Files" export of a copy; the staged file is never exposed by path.
private struct PluginActionExportPicker: UIViewControllerRepresentable {
    let url: URL
    let completion: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(completion: completion) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let completion: (Bool) -> Void
        init(completion: @escaping (Bool) -> Void) { self.completion = completion }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            completion(true)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            completion(false)
        }
    }
}
