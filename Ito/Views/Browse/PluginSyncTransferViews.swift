import SwiftUI

/// The server and account a one-time transfer talks to. The address is shown in full, never shortened.
private struct PluginTransferServerSection: View {
    let caption: String
    let address: String
    let accountLabel: String?

    var body: some View {
        Section {
            PluginFactRow(caption) {
                Text(verbatim: address).fontWeight(.semibold).textSelection(.enabled)
            }
            if let accountLabel {
                Text("Account: \(accountLabel)", comment: "Account line in a transfer header. The placeholder is the account label on the server.")
            }
        }
    }
}

// MARK: - Send My Library

/// Previewed, explicit back-fill of library membership. Send queues exactly the previewed titles.
struct PluginSendLibraryView: View {
    @StateObject private var model: PluginSendLibraryViewModel
    private let onFinished: () -> Void

    init(model: @autoclosure @escaping () -> PluginSendLibraryViewModel, onFinished: @escaping () -> Void) {
        _model = StateObject(wrappedValue: model())
        self.onFinished = onFinished
    }

    var body: some View {
        NavigationView {
            Form {
                switch model.phase {
                case .unavailable:
                    Section { Text("Server access is off. Review it to send your library.", comment: "Shown in Send My Library when the server connection is off") }
                case .loading where model.preview == nil:
                    Section { ProgressView() }
                default:
                    content
                }
            }
            .navigationTitle(Text("Send My Library", comment: "Title of the one-time library back-fill preview"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Dismisses the transfer without sending")) { onFinished() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Send", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Queues the previewed library titles for the server")) {
                        Task { if await model.send() { onFinished() } }
                    }
                    .disabled(!model.canSend)
                }
            }
            .task { await model.load() }
        }
        .navigationViewStyle(.stack)
    }

    @ViewBuilder
    private var content: some View {
        PluginTransferServerSection(
            caption: String(localized: "Send to", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Caption above the server address a library will be sent to"),
            address: model.serverAddress, accountLabel: model.accountLabel)
        if case .failed(let failure) = model.phase {
            Section { Text(message(for: failure)) }
        }
        if let preview = model.preview {
            Section {
                countRow(String(localized: "Add to server library", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Preview row: titles that will be added to the server's library"),
                         count: preview.addCount)
                countRow(String(localized: "Already on the server", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Preview row: titles the server already has"),
                         count: preview.alreadyOnServerCount)
            } header: {
                Text("Preview", comment: "Section header above the counts of what will be sent")
            } footer: {
                Text("Only library membership is queued, then delivered in order. Ratings, notes, dates and read history aren't sent.",
                     comment: "Footer explaining exactly what Send My Library queues")
            }
        }
    }

    private func countRow(_ title: String, count: Int) -> some View {
        HStack {
            Text(verbatim: title)
            Spacer()
            Text("\(count) titles", comment: "A count of titles. The number is how many.").foregroundColor(.secondary)
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }

    private func message(for failure: PluginSendLibraryViewModel.Failure) -> String {
        switch failure {
        case .previewFailed:
            return String(localized: "Ito couldn't prepare the preview.", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Shown when the library preview can't be read")
        case .sendFailed:
            return String(localized: "Ito couldn't confirm your library was queued. The preview shows the current state.", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Shown when Send My Library failed")
        case .serverChanged:
            return String(localized: "The server or account changed. Nothing was sent.", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Shown when the server changed while sending the library")
        }
    }
}

// MARK: - Match Server State

/// Previewed, confirmed, destructive copy of the server's state into Ito. Every lowering change is listed and reachable.
struct PluginMatchServerStateView: View {
    @StateObject private var model: PluginMatchServerStateViewModel
    @State private var confirmingApply = false
    private let onFinished: () -> Void

    init(model: @autoclosure @escaping () -> PluginMatchServerStateViewModel, onFinished: @escaping () -> Void) {
        _model = StateObject(wrappedValue: model())
        self.onFinished = onFinished
    }

    var body: some View {
        NavigationView {
            Form {
                switch model.phase {
                case .unavailable:
                    Section { Text("Server access is off. Review it to match the server.", comment: "Shown in Match Server State when the server connection is off") }
                case .loading where model.preview == nil:
                    Section { ProgressView() }
                default:
                    content
                }
            }
            .navigationTitle(Text("Match Server State", comment: "Title of the screen previewing copying server state into Ito"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Dismisses the transfer without changing anything")) { onFinished() }
                }
            }
            .task { await model.load() }
            .confirmationDialog(
                Text("Apply server state to Ito?", comment: "Title of the final confirmation before Ito's state is changed to match the server"),
                isPresented: $confirmingApply, titleVisibility: .visible
            ) {
                Button(role: .destructive) {
                    Task { if await model.apply() { onFinished() } }
                } label: {
                    Text("Apply Server State to Ito", comment: "Destructive button that applies the previewed changes")
                }
                Button(String(localized: "Cancel", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Dismisses the confirmation; nothing is written"), role: .cancel) {}
            } message: {
                Text("Ito will make the changes listed here so it matches the server.",
                     comment: "Detail of the final confirmation; the listed changes are shown on the screen behind it")
            }
        }
        .navigationViewStyle(.stack)
    }

    @ViewBuilder
    private var content: some View {
        PluginTransferServerSection(
            caption: String(localized: "Copy from", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Caption above the server address Ito's state will be copied from"),
            address: model.serverAddress, accountLabel: model.accountLabel)
        switch model.phase {
        case .blockedUnknown:
            Section {
                Text("Ito can't confirm whether some earlier changes reached the server, so it can't match the server yet. Check them in Sync Settings › Waiting Changes.",
                     comment: "Shown when Match Server State is blocked by changes with an unknown delivery outcome. Tells the person where to check them: the Waiting Changes screen inside Sync Settings")
            }
        case .failed(let failure):
            Section {
                Text(message(for: failure))
                Button {
                    Task { await model.load() }
                } label: {
                    Text("Review Again", comment: "Reloads the preview after a problem").frame(minHeight: 44, alignment: .leading)
                }
            }
            changes
        default:
            changes
        }
    }

    @ViewBuilder
    private var changes: some View {
        if model.preview != nil {
            if model.groups.isEmpty {
                Section { Text("Ito already matches the server.", comment: "Shown when Match Server State would change nothing") }
            } else {
                Section {
                    ForEach(model.groups) { group in
                        NavigationLink {
                            PluginMatchChangeListView(group: group)
                        } label: {
                            HStack {
                                Text(verbatim: PluginMatchChangeText.title(group.kind))
                                    .foregroundColor(group.kind.isLowering ? .red : .primary)
                                Spacer()
                                Text(group.changes.count, format: .number).foregroundColor(.secondary)
                            }
                            .frame(minHeight: 44)
                            .accessibilityElement(children: .combine)
                        }
                    }
                } header: {
                    Text("Changes to Ito", comment: "Section header listing what Match Server State would change in Ito")
                } footer: {
                    Text("Downloads aren't deleted. Each list opens in full.", comment: "Footer under the Match Server State change list")
                }
                Section {
                    Button(role: .destructive) {
                        confirmingApply = true
                    } label: {
                        HStack {
                            Spacer()
                            if model.phase == .applying { ProgressView() }
                            Text("Apply Server State…", comment: "Destructive button that opens the final confirmation")
                            Spacer()
                        }
                        .frame(minHeight: 44)
                    }
                    .disabled(!model.canApply)
                }
            }
        }
    }

    private func message(for failure: PluginMatchServerStateViewModel.Failure) -> String {
        switch failure {
        case .previewFailed:
            return String(localized: "Ito couldn't read the server's full state, so nothing can be matched.", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Shown when the server state preview can't be read completely")
        case .applyUnconfirmed:
            return String(localized: "Ito couldn't confirm whether the changes were applied. Review your library before trying again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Shown when applying the server state failed and its outcome is unknown")
        case .superseded:
            return String(localized: "Your library changed while you were reviewing. Nothing was applied.", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Shown when local changes made the preview out of date")
        case .serverChanged:
            return String(localized: "The server or account changed. Nothing was applied.", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Shown when the server changed while matching")
        }
    }
}

private enum PluginMatchChangeText {
    static func title(_ kind: PluginMatchChangeKind) -> String {
        switch kind {
        case .removeFromLibrary:
            return String(localized: "Remove from Ito library", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Match Server State change: titles removed from Ito's library")
        case .markUnread:
            return String(localized: "Mark chapters unread", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Match Server State change: chapters marked unread")
        case .removeBookmarks:
            return String(localized: "Remove bookmarks", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Match Server State change: bookmarks removed")
        case .lowerPagePosition:
            return String(localized: "Lower page position", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Match Server State change: reading positions moved back")
        case .addToLibrary:
            return String(localized: "Add to Ito library", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Match Server State change: titles added to Ito's library")
        }
    }
}

/// One full list of the changes in a group. Titles and chapter labels are library and source data.
private struct PluginMatchChangeListView: View {
    let group: PluginMatchChangeGroup

    var body: some View {
        List(group.changes) { change in
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: change.title)
                if let chapter = change.chapterLabel {
                    Text(verbatim: chapter).font(.subheadline).foregroundColor(.secondary)
                }
            }
            .frame(minHeight: 44, alignment: .leading)
            .accessibilityElement(children: .combine)
        }
        .navigationTitle(Text(verbatim: PluginMatchChangeText.title(group.kind)))
        .navigationBarTitleDisplayMode(.inline)
    }
}
