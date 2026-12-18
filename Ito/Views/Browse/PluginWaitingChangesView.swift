import SwiftUI

/// Every waiting and paused change of one server, with what it changes and why it waits, above them the deliveries
/// whose outcome Ito cannot know. Discarding removes changes from Ito's queue only; it never undoes anything the
/// server accepted.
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
            case .loading where model.paused.isEmpty && model.waiting.isEmpty && model.unknown.isEmpty:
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
            Button(String(localized: "Cancel", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Dismisses the discard confirmation"), role: .cancel) {}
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
        if !model.unknown.isEmpty {
            Section {
                ForEach(model.unknown) { outcome in
                    PluginUnknownOutcomeRow(
                        outcome: outcome,
                        isEnabled: model.canResolveUnknown(outcome),
                        resolve: { resolution in Task { await model.resolveUnknown(outcome, resolution) } })
                }
            } header: {
                Text("Needs a Check · \(model.unknown.count)", comment: "Section header: deliveries whose result Ito can't know. The number is how many.")
            }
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
        if model.paused.isEmpty && model.waiting.isEmpty && model.unknown.isEmpty, model.phase == .ready {
            Section {
                Text("Nothing is waiting to be sent.", comment: "Shown when no sync changes are queued")
            }
        }
    }

    private func message(for failure: PluginWaitingChangesViewModel.Failure) -> String {
        switch failure {
        case .loadFailed:
            return String(localized: "Ito couldn't read the waiting changes.", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Shown when the queue of sync changes can't be read")
        case .retryFailed:
            return String(localized: "Couldn't retry the paused changes.", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Shown when retrying paused sync changes failed.")
        case .discardFailed:
            return String(localized: "Couldn't discard the paused changes.", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Shown when discarding paused sync changes failed.")
        case .resolveFailed:
            return String(localized: "Ito couldn't finish that. What still needs a check is listed below.", bundle: AppLocalization.bundle, locale: AppLocalization.locale,
                          comment: "Shown when releasing a delivery whose result is unknown did not finish. The list below is refreshed")
        case .outcomeChanged:
            return String(localized: "The server or the list changed, so Ito didn't act on that. Review the list and try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale,
                          comment: "Shown when the server or the item changed after Waiting Changes loaded and the person's choice was not applied")
        }
    }
}

/// One delivery whose outcome Ito can't know. The person checks the server first; Ito never claims the earlier
/// request was undone. Titles are library data; the sentences around them come from structured facts.
private struct PluginUnknownOutcomeRow: View {
    let outcome: PluginSyncUnknownOutcome
    let isEnabled: Bool
    let resolve: (PluginSyncUnknownResolution) -> Void
    @State private var confirmingDiscard = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title = outcome.title {
                Text(verbatim: title).font(.headline)
                Text("\(outcome.waitingCount) waiting",
                     comment: "Needs a Check row: how many changes for this series are waiting. The placeholder is a number, which needs plural forms.")
                    .font(.footnote).foregroundColor(.secondary)
                Text("Ito can't tell whether the last change for this series reached the server. Check the server, then choose what happens to the waiting changes.",
                     comment: "Explanation on a Needs a Check row for one series")
                    .font(.footnote).foregroundColor(.secondary)
                Button {
                    resolve(.sendAgain)
                } label: {
                    Text("Send Again", comment: "Button that keeps this series' waiting changes and sends them again")
                        .frame(minHeight: 44, alignment: .leading)
                }
                .buttonStyle(.borderless)
                .disabled(!isEnabled)
                Button(role: .destructive) {
                    confirmingDiscard = true
                } label: {
                    Text("Discard Waiting Changes", comment: "Destructive button that drops this series' waiting changes")
                        .frame(minHeight: 44, alignment: .leading)
                }
                .buttonStyle(.borderless)
                .disabled(!isEnabled)
            } else {
                Text("A server action", comment: "Needs a Check row title for an action on the whole server rather than one series")
                    .font(.headline)
                Text("Ito can't tell whether the server finished an action it asked for. Sync for this server waits until you've checked the server.",
                     comment: "Explanation on the Needs a Check row for a server-wide action whose result is unknown")
                    .font(.footnote).foregroundColor(.secondary)
                Button {
                    resolve(.discard)
                } label: {
                    Text("I've Checked the Server", comment: "Button that lets sync continue after the person checked the server")
                        .frame(minHeight: 44, alignment: .leading)
                }
                .buttonStyle(.borderless)
                .disabled(!isEnabled)
            }
        }
        .padding(.vertical, 4)
        .confirmationDialog(
            Text("Discard \(outcome.waitingCount) waiting changes?",
                 comment: "Confirmation title. The number is how many of this series' waiting changes will be discarded."),
            isPresented: $confirmingDiscard, titleVisibility: .visible
        ) {
            Button(role: .destructive) {
                resolve(.discard)
            } label: {
                Text("Discard Waiting Changes", comment: "Destructive button that drops this series' waiting changes")
            }
            Button(String(localized: "Cancel", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Dismisses the discard confirmation"), role: .cancel) {}
        } message: {
            Text("They won't be sent. Ito doesn't change anything on the server, and the server keeps whatever it already has.",
                 comment: "Confirmation detail for discarding a series' waiting changes after an unknown delivery")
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
            return String(localized: "Library change", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Waiting change kind: library membership")
        case .categories:
            return String(localized: "Category change", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Waiting change kind: categories")
        case .readState:
            return String(localized: "Marked read", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Waiting change kind: chapter marked read")
        case .pageProgress:
            if let page = change.page {
                return String(localized: "Page \(page)", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Waiting change kind: reading position. The number is the page.")
            }
            return String(localized: "Page progress", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Waiting change kind: reading position")
        case .bookmarks:
            return String(localized: "Bookmark", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Waiting change kind: chapter bookmark")
        }
    }

    private var why: String {
        guard let reason = change.pauseReason else {
            guard let next = change.nextAttempt else {
                return String(localized: "Waiting its turn", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Why a queued change has not been sent yet")
            }
            let relative = RelativeDateTimeFormatter().localizedString(for: next, relativeTo: Date())
            return String(localized: "Next try \(relative)", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "When a queued change is next attempted. The placeholder is a relative time such as “in 1 min”.")
        }
        switch reason {
        case .configurationChanged:
            return String(localized: "Paused: the server settings changed", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Why a change is paused")
        case .unknownOrigin:
            return String(localized: "Paused: the server address isn't confirmed", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Why a change is paused")
        case .credentials:
            return String(localized: "Paused: sign in again", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Why a change is paused")
        case .missingRemote:
            return String(localized: "Paused: not found on the server", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Why a change is paused")
        case .sourceUnavailable:
            return String(localized: "Paused: the source is unavailable", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Why a change is paused")
        case .incompatible:
            return String(localized: "Paused: the source needs an update", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Why a change is paused")
        case .sourceError:
            return String(localized: "Paused: the source reported an error", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Why a change is paused")
        case .retryLimit:
            if change.failureCount > 0 {
                return String(localized: "Paused: stopped after \(change.failureCount) failed tries", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Why a change is paused. The number is how many tries failed.")
            }
            return String(localized: "Paused: stopped after repeated failures", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Why a change is paused")
        }
    }
}
