import SwiftUI

/// Per-server sync topics. Each switch is the effective value: plugin support, the saved preference, and the
/// current approval must all allow it. Writes go through the authority, which revalidates the binding.
/// Hosted inside a `NavigationView` (it pushes Waiting Changes and Category Mapping and presents the one-time transfers).
struct PluginSyncSettingsView: View {
    @StateObject private var model: PluginSyncSettingsViewModel
    @State private var transfer: Transfer?

    private enum Transfer: String, Identifiable {
        case sendLibrary, matchServerState
        var id: String { rawValue }
    }

    init(model: @autoclosure @escaping () -> PluginSyncSettingsViewModel) {
        _model = StateObject(wrappedValue: model())
    }

    var body: some View {
        Form {
            if model.phase == .unavailable {
                Section {
                    Text("Sync is off for this server. Review server access to turn it on.",
                         comment: "Shown on the sync screen when the server connection is off or can't be read")
                }
            } else {
                headerSection
                sendSection
                receiveSection
                if model.offersCategoryMapping { mappingSection }
                statusSection
                transfersSection
                readingCompletionSection
                if case .failed(let failure) = model.phase {
                    Section { Text(message(for: failure)) }
                }
            }
        }
        .navigationTitle(Text("Sync with Server", comment: "Title of the screen that configures syncing with a server"))
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.load() }
        .sheet(item: $transfer, onDismiss: { Task { await model.load() } }) { transfer in
            switch transfer {
            case .sendLibrary:
                PluginSendLibraryView(model: model.makeSendLibraryModel(), onFinished: { self.transfer = nil })
            case .matchServerState:
                PluginMatchServerStateView(model: model.makeMatchModel(), onFinished: { self.transfer = nil })
            }
        }
    }

    // MARK: Sections

    private var headerSection: some View {
        Section {
            Text(headerText)
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
    }

    private var headerText: String {
        let address = model.binding?.base.url.absoluteString ?? ""
        if let account = model.accountLabel {
            return String(localized: "Sync \(model.pluginName) with \(address), account \(account).", bundle: AppLocalization.bundle, locale: AppLocalization.locale,
                          comment: "Sync screen header. First: plugin name. Second: full server address. Third: account label on that server.")
        }
        return String(localized: "Sync \(model.pluginName) with \(address).", bundle: AppLocalization.bundle, locale: AppLocalization.locale,
                      comment: "Sync screen header when the server has no account label. First: plugin name. Second: full server address.")
    }

    private var sendSection: some View {
        Section {
            ForEach(model.sendRows, id: \.self) { topic in
                Toggle(isOn: sendBinding(topic)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: title(for: topic))
                        if let caption = caption(for: topic) {
                            Text(verbatim: caption).font(.footnote).foregroundColor(.secondary)
                        }
                    }
                }
                .frame(minHeight: 44)
                .accessibilityHint(Text("Sends this to the server",
                                        comment: "VoiceOver hint on a sync switch that sends data from Ito to the server"))
            }
        } header: {
            Text("Send to Server", comment: "Section header for the sync topics Ito sends to the server")
        }
    }

    private var receiveSection: some View {
        Section {
            ForEach(model.receiveRows, id: \.self) { topic in
                Toggle(isOn: receiveBinding(topic)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: title(for: topic))
                        Text(verbatim: caption(for: topic)).font(.footnote).foregroundColor(.secondary)
                    }
                }
                .frame(minHeight: 44)
                .accessibilityHint(Text("Receives this from the server",
                                        comment: "VoiceOver hint on a sync switch that applies data from the server to Ito"))
            }
        } header: {
            Text("Receive from Server", comment: "Section header for the sync topics Ito applies from the server")
        }
    }

    private var mappingSection: some View {
        Section {
            NavigationLink {
                PluginCategoryMappingView(model: model.makeCategoryMappingModel())
            } label: {
                Text("Category Mapping", comment: "Row that opens the screen mapping server categories to Ito categories")
                    .frame(minHeight: 44, alignment: .leading)
            }
        }
    }

    private var statusSection: some View {
        Section {
            if model.pendingCount > 0 || model.unknownCount > 0 {
                NavigationLink {
                    PluginWaitingChangesView(model: model.makeWaitingModel())
                } label: { waitingRow }
            } else {
                waitingRow
            }
            if model.pausedCount > 0 {
                NavigationLink {
                    PluginWaitingChangesView(model: model.makeWaitingModel())
                } label: { pausedRow }
            } else {
                pausedRow
            }
            Button {
                Task { await model.syncNow() }
            } label: {
                HStack {
                    Spacer()
                    if model.phase == .syncing { ProgressView() }
                    Label(String(localized: "Sync Now", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Button that syncs this server immediately"),
                          systemImage: "arrow.triangle.2.circlepath")
                    Spacer()
                }
                .frame(minHeight: 44)
            }
            .disabled(!model.canSyncNow)
        } header: {
            Text("Status", comment: "Section header for waiting and paused sync counts")
        } footer: {
            if model.anyTopicOn {
                Text("Only new changes are queued; no history is backfilled. Send My Library sends library membership only, never earlier read history.",
                     comment: "Footer under sync status explaining that turning a topic on doesn't back-fill history")
            } else {
                Text("Unavailable: turn on a topic first", comment: "Footer explaining why Sync Now is disabled")
            }
        }
    }

    private var waitingRow: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Waiting to send", comment: "Sync status row: changes queued for the server")
                if model.unknownCount > 0 {
                    Text("\(model.unknownCount) need a check",
                         comment: "Caption under the waiting count: how many deliveries have a result Ito can't know and need the person to check the server. The placeholder is a number, which needs plural forms.")
                        .font(.footnote).foregroundColor(.orange)
                }
            }
            Spacer()
            Text(model.pendingCount, format: .number).foregroundColor(.secondary)
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }

    private var pausedRow: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Paused", comment: "Sync status row: changes that stopped and need review")
                if model.pausedCount > 0 {
                    Text("Needs your review", comment: "Caption under the paused count")
                        .font(.footnote).foregroundColor(.secondary)
                }
            }
            Spacer()
            Text(model.pausedCount, format: .number)
                .foregroundColor(model.pausedCount > 0 ? .orange : .secondary)
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }

    private var transfersSection: some View {
        Section {
            Button { transfer = .sendLibrary } label: {
                transferRow(Text("Send My Library…", comment: "Row that opens the one-time library back-fill preview"), color: .primary)
            }
            .disabled(!model.canSendLibrary)
            Button { transfer = .matchServerState } label: {
                transferRow(Text("Match Server State…", comment: "Row that opens the destructive preview of copying server state into Ito"), color: .red)
            }
            .disabled(model.phase == .syncing)
        } header: {
            Text("One-Time Transfers", comment: "Section header for explicit one-time sync actions")
        } footer: {
            if !model.canSendLibrary {
                Text("Send My Library needs Library turned on under Send to Server.",
                     comment: "Footer explaining why Send My Library is disabled")
            }
        }
    }

    private func transferRow(_ title: Text, color: Color) -> some View {
        HStack {
            title.foregroundColor(color)
            Spacer()
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundColor(.secondary)
                .accessibilityHidden(true)
        }
        .frame(minHeight: 44)
    }

    private var readingCompletionSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text("Reading completion", comment: "Name of the separate feature that reports finished chapters to the source")
                Text("Ito already reports chapters you finish to this source. It keeps working whatever these switches say.",
                     comment: "Explains that completion reporting is independent of the sync switches")
                    .font(.footnote).foregroundColor(.secondary)
            }
            .accessibilityElement(children: .combine)
        } header: {
            Text("Separate from Sync", comment: "Section header for features that don't depend on the sync switches")
        }
    }

    // MARK: Bindings and copy

    private func sendBinding(_ topic: PluginSyncSendTopic) -> Binding<Bool> {
        Binding(
            get: { model.sendOn.contains(topic) },
            set: { on in Task { await model.setSend(topic, on: on) } }
        )
    }

    private func receiveBinding(_ topic: PluginSyncReceiveTopic) -> Binding<Bool> {
        Binding(
            get: { model.receiveOn.contains(topic) },
            set: { on in Task { await model.setReceive(topic, on: on) } }
        )
    }

    private func title(for topic: PluginSyncSendTopic) -> String {
        switch topic {
        case .library:
            return String(localized: "Library", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Sync topic: whether library membership is sent to the server.")
        case .categories:
            return String(localized: "Categories", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Sync topic: whether library categories are sent to the server.")
        case .readState:
            return String(localized: "Read State", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Sync topic: whether chapter read state is sent to the server.")
        case .pageProgress:
            return String(localized: "Page Progress", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Sync topic: whether the current page position is sent to the server.")
        case .bookmarks:
            return String(localized: "Bookmarks", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Sync topic: whether chapter bookmarks are sent to the server.")
        }
    }

    private func caption(for topic: PluginSyncSendTopic) -> String? {
        switch topic {
        case .pageProgress:
            return String(localized: "Manga only. Moves forward only.", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Caption under the page progress sync topic")
        case .bookmarks:
            return String(localized: "Adds only.", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Caption under the bookmarks sync topic: bookmarks are added, never removed")
        case .library, .categories, .readState:
            return nil
        }
    }

    private func title(for topic: PluginSyncReceiveTopic) -> String {
        switch topic {
        case .libraryAndCategories:
            return String(localized: "Library and Categories", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Sync topic: whether the server's library membership and categories are applied to Ito.")
        case .readState:
            return String(localized: "Read State", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Sync topic: whether the server's read state is applied to Ito.")
        }
    }

    private func caption(for topic: PluginSyncReceiveTopic) -> String {
        switch topic {
        case .libraryAndCategories:
            return String(localized: "Adds only; never removes.", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Caption under the receive library topic: incoming changes add entries and never remove them.")
        case .readState:
            return String(localized: "Marks read; never unread.", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Caption under the receive read-state topic: incoming changes only mark chapters read.")
        }
    }

    private func message(for failure: PluginSyncSettingsViewModel.Failure) -> String {
        switch failure {
        case .updateFailed:
            return String(localized: "Couldn't change this setting. Ito reloaded the current server state.", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Shown when a sync topic change was rejected or failed.")
        case .syncFailed:
            return String(localized: "Sync didn't finish. Ito didn't confirm the server state.", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Shown when a manual sync did not complete.")
        }
    }
}
