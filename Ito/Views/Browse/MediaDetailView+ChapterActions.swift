import SwiftUI
import ito_runner

/// The chapter menu, Mark Previous as Read, selection mode and server actions of the series page.
extension MediaDetailView {
    /// The chapter's menu: its read state, its bookmark, Mark Previous as Read, and the download actions it can take.
    @ViewBuilder
    func chapterMenu(for chapter: M.Chapter) -> some View {
        let read = viewModel.isRead(chapter)
        let bookmarked = viewModel.isBookmarked(chapter)
        Button {
            Task { await viewModel.setChapterRead(!read, for: chapter) }
        } label: {
            Label {
                if read {
                    Text("Mark as Unread", comment: "Chapter menu: mark this chapter as unread")
                } else {
                    Text("Mark as Read", comment: "Chapter menu: mark this chapter as read")
                }
            } icon: {
                Image(systemName: read ? "circle" : "checkmark.circle")
            }
        }
        if let preview = viewModel.markPreviousPreview(for: chapter) {
            Button {
                markPreviousRequest = MarkPreviousRequest(chapter: chapter, preview: preview)
            } label: {
                Label {
                    Text("Mark Previous as Read…", comment: "Chapter menu: opens a preview of marking every earlier chapter as read")
                } icon: {
                    Image(systemName: "checkmark.circle")
                }
            }
        }
        Button {
            Task { await viewModel.setBookmarked(!bookmarked, for: chapter) }
        } label: {
            Label {
                if bookmarked {
                    Text("Remove Bookmark", comment: "Chapter menu: remove this chapter's bookmark on this device")
                } else {
                    Text("Add Bookmark", comment: "Chapter menu: bookmark this chapter on this device")
                }
            } icon: {
                Image(systemName: bookmarked ? "bookmark.slash" : "bookmark")
            }
        }
        let downloadActions = viewModel.downloadActions(for: chapter)
        if !downloadActions.isEmpty {
            Divider()
            downloadMenu(for: chapter, actions: downloadActions)
        }
        if viewModel.serverActions.sourceSupportsActions {
            Divider()
            Button {
                Task { await viewModel.chooseServerActions(for: chapter) }
            } label: {
                Label {
                    Text("Server Actions…", comment: "Chapter menu: opens the actions the server offers for this chapter. They run on the server, not on this iPhone.")
                } icon: {
                    Image(systemName: "server.rack")
                }
            }
            .disabled(!viewModel.serverActions.canStartAction)
        }
    }

    // MARK: Server actions

    /// Source Actions and Select sit at the trailing edge; selection mode swaps them for Done.
    @available(iOS 16.0, *)
    @ToolbarContentBuilder
    var serverToolbar: some ToolbarContent {
        if viewModel.serverActions.isSelecting {
            ToolbarItem(placement: .navigationBarTrailing) {
                doneSelectionButton
            }
        } else {
            if !viewModel.serverActions.entryActions.isEmpty {
                ToolbarItem(placement: .navigationBarTrailing) {
                    sourceActionsMenu
                }
            }
            if viewModel.serverActions.offersChapterActions {
                ToolbarItem(placement: .navigationBarTrailing) {
                    selectChaptersButton
                }
            }
        }
    }

    var legacyServerToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigationBarTrailing) {
            if viewModel.serverActions.isSelecting {
                doneSelectionButton
            } else {
                if !viewModel.serverActions.entryActions.isEmpty {
                    sourceActionsMenu
                }
                if viewModel.serverActions.offersChapterActions {
                    selectChaptersButton
                }
            }
        }
    }

    private var doneSelectionButton: some View {
        Button {
            viewModel.serverActions.endSelection()
        } label: {
            Text("Done", comment: "Button that leaves chapter selection mode")
                .frame(minHeight: 44)
        }
    }

    private var selectChaptersButton: some View {
        Button {
            viewModel.serverActions.beginSelection()
        } label: {
            Text("Select", comment: "Button that starts selecting chapters for server actions")
                .frame(minHeight: 44)
        }
        .disabled(!viewModel.serverActions.canStartAction)
    }

    /// The server's actions for the series itself. They run on the server and are loaded fresh when the screen opens.
    private var sourceActionsMenu: some View {
        let actions = viewModel.serverActions.entryActions
        return Menu {
            ForEach(actions, id: \.id) { action in
                Button(action.title, role: action.risk == .destructive ? .destructive : nil) {
                    Task { await viewModel.serverActions.perform(actionID: action.id, target: .entry) }
                }
                .disabled(!action.enabled || !viewModel.serverActions.canStartAction)
            }
        } label: {
            Image(systemName: "server.rack")
                .frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel(Text("Source Actions", comment: "VoiceOver label of the menu of actions the source's server offers for this series"))
    }

    /// Selection mode's bottom bar: the exact number selected and the server actions for them.
    @ViewBuilder
    var selectionBar: some View {
        if viewModel.serverActions.isSelecting {
            let count = viewModel.serverActions.selectedKeys.count
            HStack(spacing: 12) {
                Button {
                    if count == 0 {
                        viewModel.serverActions.selectAll(viewModel.displayedChapters.map(\.key))
                    } else {
                        viewModel.serverActions.clearSelection()
                    }
                } label: {
                    if count == 0 {
                        Text("Select All", comment: "Button that selects every chapter shown in the list")
                    } else {
                        Text("Clear", comment: "Button that clears the chapter selection")
                    }
                }
                .frame(minHeight: 44)
                Spacer()
                Text("\(count) selected", comment: "Chapter selection bar: how many chapters are selected. The placeholder is a number, which needs plural forms.")
                    .foregroundStyle(.secondary)
                Button {
                    Task { await viewModel.chooseServerActionsForSelection() }
                } label: {
                    Label {
                        Text("Server Actions", comment: "Button in the chapter selection bar that lists the actions the server offers for the selected chapters")
                    } icon: {
                        Image(systemName: "server.rack")
                    }
                    .frame(minHeight: 44)
                }
                .disabled(count == 0 || !viewModel.serverActions.canStartAction)
            }
            .padding(.horizontal, 16)
            .background(.bar)
        }
    }

    /// A server action's result that needs the user's attention: partly done, or not confirmed.
    @ViewBuilder
    var serverActionBanner: some View {
        switch viewModel.serverActions.banner {
        case .partial(let succeeded, let failed, let retry):
            VStack(alignment: .leading, spacing: 4) {
                Text("Partly done on the server", comment: "Banner: a server action finished for some chapters and failed for others")
                    .font(.subheadline.weight(.semibold))
                Text("\(succeeded) succeeded, \(failed) failed. Nothing was undone.", comment: "Banner: counts for a partly finished server action. The first placeholder is the number that succeeded and the second the number that failed; both need plural forms.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                HStack {
                    if retry != nil {
                        Button {
                            Task { await viewModel.serverActions.retryFailed() }
                        } label: {
                            Text("Retry \(failed) Failed", comment: "Banner button: runs the server action again for the chapters that failed. The placeholder is the number that failed, which needs plural forms.")
                                .frame(minHeight: 44)
                        }
                        .disabled(!viewModel.serverActions.canStartAction)
                    }
                    Spacer()
                    Button {
                        viewModel.serverActions.dismissBanner()
                    } label: {
                        Text("Dismiss", comment: "Banner button that closes the partly finished server action notice")
                            .frame(minHeight: 44)
                    }
                }
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
        case .unconfirmed:
            VStack(alignment: .leading, spacing: 4) {
                Text("Couldn't confirm the server action", comment: "Banner: the server's result for an action could not be confirmed")
                    .font(.subheadline.weight(.semibold))
                Text("It may or may not have applied. Server actions stay off until you check the status.", comment: "Banner: an unconfirmed server action blocks further server actions until the status is checked")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button {
                    Task { await viewModel.serverActions.checkStatus() }
                } label: {
                    Text("Check Status", comment: "Banner button: reloads the series so the user can see what the server now holds")
                        .frame(minHeight: 44)
                }
                .disabled(viewModel.serverActions.isBusy)
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
        case nil:
            EmptyView()
        }
    }

    /// The chapter's download actions, headed by its state where the state explains what to do next.
    @ViewBuilder
    private func downloadMenu(for chapter: M.Chapter, actions: [ChapterDownloadAction]) -> some View {
        if let activity = viewModel.replacementState(for: chapter) {
            // A replacement heads the menu over the saved copy; the copy's reading and deletion stay listed below it.
            activity.replacementLabel
        } else if let state = viewModel.downloadState(for: chapter), state.explainsMenu {
            state.label
        }
        ForEach(actions) { action in
            Button(role: action == .delete ? .destructive : nil) {
                if action == .replace {
                    Task { replacementPreview = await viewModel.replacementPreview(for: chapter) }
                } else {
                    viewModel.performDownloadAction(action, for: chapter)
                }
            } label: {
                Label { action.title } icon: { Image(systemName: action.systemImage) }
            }
        }
    }
}

/// One Mark Previous as Read preview, presented for the chapter whose menu opened it.
struct MarkPreviousRequest<C>: Identifiable {
    let id = UUID()
    let chapter: C
    let preview: MediaDetailMarkPreviousPreview
}

/// Shows which earlier chapters Mark Previous as Read will change before anything is marked, and whether that
/// read state is sent to the server.
struct MarkPreviousPreviewSheet: View {
    let preview: MediaDetailMarkPreviousPreview
    let loadSyncStatus: () async -> MediaDetailReadSyncStatus?
    let onConfirm: () -> Void
    let onCancel: () -> Void

    @State private var syncStatus: MediaDetailReadSyncStatus?

    var body: some View {
        NavigationView {
            List {
                Section {
                    HStack {
                        Text("Unread chapters to mark", comment: "Mark Previous preview: how many earlier unread chapters will be marked read")
                        Spacer()
                        Text(preview.unreadCount, format: .number)
                    }
                    .accessibilityElement(children: .combine)
                    HStack {
                        Text("Already read", comment: "Mark Previous preview: how many earlier chapters are already read and will keep their state")
                        Spacer()
                        Text(preview.alreadyReadCount, format: .number)
                    }
                    .accessibilityElement(children: .combine)
                } footer: {
                    Text("Chapters that are already read keep their state.", comment: "Mark Previous preview footer: already-read chapters are not changed")
                }
                if !preview.ranges.isEmpty {
                    Section {
                        ForEach(preview.ranges, id: \.self) { range in
                            Text(Self.label(for: range))
                        }
                    } header: {
                        Text("Chapters to mark", comment: "Mark Previous preview: heading of the list of chapter number ranges that will be marked read")
                    }
                }
                if let syncStatus {
                    Section {
                        HStack {
                            Text("Send read state to server", comment: "Mark Previous preview: row saying whether marking chapters read is sent to the server")
                            Spacer()
                            Self.text(for: syncStatus)
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    } footer: {
                        if syncStatus == .off {
                            Text("Marked chapters stay on this iPhone. Change this in sync settings.", comment: "Mark Previous preview footer: read state is not sent to the server because read sync is off")
                        }
                    }
                }
            }
            .navigationTitle(String(localized: "Mark Previous as Read", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Title of the sheet previewing a Mark Previous as Read action"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(action: onCancel) {
                        Text("Cancel", comment: "Button that dismisses the Mark Previous as Read preview without marking anything")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action: onConfirm) {
                        Text("Mark Previous as Read", comment: "Button that marks every earlier chapter as read after the preview")
                    }
                    .disabled(preview.unreadCount == 0)
                }
            }
        }
        .task { syncStatus = await loadSyncStatus() }
    }

    private static func number(_ value: Double) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 3
        return formatter.string(from: NSNumber(value: value)) ?? ""
    }

    /// "12" for one chapter, "1–12" for a run.
    private static func label(for range: MediaDetailChapterRange) -> String {
        let first = number(range.first)
        guard range.first != range.last else { return first }
        let last = number(range.last)
        return String(localized: "\(first)–\(last)", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Mark Previous preview: a run of chapter numbers. The first placeholder is the first chapter number and the second is the last, both already formatted.")
    }

    private static func text(for status: MediaDetailReadSyncStatus) -> Text {
        switch status {
        case .off:
            return Text("Off in sync settings", comment: "Mark Previous preview: sending read state to the server is turned off in sync settings")
        case .on:
            return Text("On", comment: "Mark Previous preview: sending read state to the server is turned on")
        case .waiting(let count):
            return Text("\(count) waiting", comment: "Mark Previous preview: how many read-state changes are waiting to be sent to the server. The placeholder is a number, which needs plural forms.")
        case .paused:
            return Text("Paused", comment: "Mark Previous preview: sending read state to the server is paused")
        case .needsCheck:
            return Text("Needs a check in Sync Settings › Waiting Changes", comment: "Mark Previous preview: sending read state waits because an earlier server delivery has an unknown result. Tells the person where to check it: the Waiting Changes screen inside Sync Settings")
        }
    }
}
