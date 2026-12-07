import SwiftUI

/// Every waiting and paused change of one server, with what it changes and why it waits.
/// Discarding removes changes from Ito's queue only; it never undoes anything the server accepted.
struct PluginWaitingChangesView: View {
    @StateObject private var model: PluginWaitingChangesViewModel
    @State private var confirmingDiscard = false

    init(model: @autoclosure @escaping () -> PluginWaitingChangesViewModel) {
        _model = StateObject(wrappedValue: model())
    }

    var body: some View {
        List {
            switch model.phase {
            case .unavailable:
                Section {
                    Text("Server access is off, so no changes are waiting.",
                         comment: "Shown on Waiting Changes when the server connection is off")
                }
            case .loading where model.paused.isEmpty && model.waiting.isEmpty:
                Section { ProgressView() }
            default:
                content
            }
        }
        .navigationTitle(Text("Waiting Changes", comment: "Title of the screen listing changes waiting to be sent"))
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.load() }
        .confirmationDialog(
            Text("Discard \(model.paused.count) paused changes?", comment: "Confirmation title. The number is how many paused changes will be discarded."),
            isPresented: $confirmingDiscard, titleVisibility: .visible
        ) {
            Button(role: .destructive) {
                Task { await model.discardPaused() }
            } label: {
                Text("Discard \(model.paused.count) Changes", comment: "Destructive button that discards the paused changes. The number is how many.")
            }
            Button(String(localized: "Cancel", comment: "Dismisses the discard confirmation"), role: .cancel) {}
        } message: {
            Text("They won't be sent to \(model.serverAddress). Your Ito library keeps its current state.",
                 comment: "Confirmation detail. The placeholder is the full server address.")
        }
    }

    @ViewBuilder
    private var content: some View {
        if case .failed(let failure) = model.phase {
            Section { Text(message(for: failure)) }
        }
        if !model.paused.isEmpty {
            Section {
                ForEach(model.paused) { PluginQueuedChangeRow(change: $0) }
            } header: {
                Text("Paused · \(model.paused.count)", comment: "Section header: paused changes. The number is how many.")
            }
            Section {
                Button {
                    Task { await model.retryPaused() }
                } label: {
                    Text("Retry Paused", comment: "Button that retries the paused changes").frame(minHeight: 44, alignment: .leading)
                }
                .disabled(!model.canResolvePaused)
                Button(role: .destructive) {
                    confirmingDiscard = true
                } label: {
                    Text("Discard…", comment: "Destructive button that opens the confirmation to discard paused changes")
                        .frame(minHeight: 44, alignment: .leading)
                }
                .disabled(!model.canResolvePaused)
            }
        }
        if !model.waiting.isEmpty {
            Section {
                ForEach(model.waiting) { PluginQueuedChangeRow(change: $0) }
            } header: {
                Text("Waiting to Send · \(model.waiting.count)", comment: "Section header: changes queued to send. The number is how many.")
            } footer: {
                Text("Discarding removes a change from Ito's queue only. It doesn't undo anything the server already accepted.",
                     comment: "Footer explaining what discarding a queued change does")
            }
        }
        if model.paused.isEmpty && model.waiting.isEmpty, model.phase == .ready {
            Section {
                Text("Nothing is waiting to be sent.", comment: "Shown when no sync changes are queued")
            }
        }
    }

    private func message(for failure: PluginWaitingChangesViewModel.Failure) -> String {
        switch failure {
        case .loadFailed:
            return String(localized: "Ito couldn't read the waiting changes.", comment: "Shown when the queue of sync changes can't be read")
        case .retryFailed:
            return String(localized: "Couldn't retry the paused changes.", comment: "Shown when retrying paused sync changes failed.")
        case .discardFailed:
            return String(localized: "Couldn't discard the paused changes.", comment: "Shown when discarding paused sync changes failed.")
        }
    }
}

/// Title and chapter label are library and source data; the sentences around them come from structured facts.
private struct PluginQueuedChangeRow: View {
    let change: PluginSyncQueuedChange

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: change.title)
            Text(verbatim: what).font(.subheadline).foregroundColor(.secondary)
            if let chapter = change.chapterLabel {
                Text(verbatim: chapter).font(.subheadline).foregroundColor(.secondary)
            }
            Text(verbatim: why).font(.footnote).foregroundColor(.secondary)
        }
        .frame(minHeight: 44, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var what: String {
        switch change.topic {
        case .library:
            return String(localized: "Library change", comment: "Waiting change kind: library membership")
        case .categories:
            return String(localized: "Category change", comment: "Waiting change kind: categories")
        case .readState:
            return String(localized: "Marked read", comment: "Waiting change kind: chapter marked read")
        case .pageProgress:
            if let page = change.page {
                return String(localized: "Page \(page)", comment: "Waiting change kind: reading position. The number is the page.")
            }
            return String(localized: "Page progress", comment: "Waiting change kind: reading position")
        case .bookmarks:
            return String(localized: "Bookmark", comment: "Waiting change kind: chapter bookmark")
        }
    }

    private var why: String {
        guard let reason = change.pauseReason else {
            guard let next = change.nextAttempt else {
                return String(localized: "Waiting its turn", comment: "Why a queued change has not been sent yet")
            }
            let relative = RelativeDateTimeFormatter().localizedString(for: next, relativeTo: Date())
            return String(localized: "Next try \(relative)", comment: "When a queued change is next attempted. The placeholder is a relative time such as “in 1 min”.")
        }
        switch reason {
        case .configurationChanged:
            return String(localized: "Paused: the server settings changed", comment: "Why a change is paused")
        case .unknownOrigin:
            return String(localized: "Paused: the server address isn't confirmed", comment: "Why a change is paused")
        case .credentials:
            return String(localized: "Paused: sign in again", comment: "Why a change is paused")
        case .missingRemote:
            return String(localized: "Paused: not found on the server", comment: "Why a change is paused")
        case .sourceUnavailable:
            return String(localized: "Paused: the source is unavailable", comment: "Why a change is paused")
        case .incompatible:
            return String(localized: "Paused: the source needs an update", comment: "Why a change is paused")
        case .sourceError:
            return String(localized: "Paused: the source reported an error", comment: "Why a change is paused")
        case .retryLimit:
            if change.failureCount > 0 {
                return String(localized: "Paused: stopped after \(change.failureCount) failed tries", comment: "Why a change is paused. The number is how many tries failed.")
            }
            return String(localized: "Paused: stopped after repeated failures", comment: "Why a change is paused")
        }
    }
}
