import Combine
import Foundation
import ito_runner

/// Drives a reusable list of plugin actions for one target (entry, chapter(s), page, source).
/// Descriptors are display data only: the shared service freshly loads, confirms and executes every
/// invocation through the composition-owned native presenter.
@MainActor
final class PluginActionPresentationViewModel: ObservableObject {
    @Published private(set) var actions: [ActionDescriptor] = []
    @Published private(set) var result: PluginActionResultPresentation?
    @Published private(set) var isLoading = false
    @Published private(set) var loadFailed = false
    @Published private(set) var runningActionID: String?
    @Published private(set) var isReleasingOutcome = false
    /// Source-level actions only: the durable gate holds an uncertain server-wide barrier.
    @Published private(set) var needsServerCheck = false

    private let service: any PluginActionServicing
    private let pluginID: String
    private let query: ActionsQuery
    private let entry: PluginDeliveryContext?
    private let onCompleted: (@MainActor (ActionResult) -> Void)?

    /// `entry` is required for entry, chapter and chapter-list targets and must be the current bound context.
    /// `onCompleted` receives terminal plugin results so the consumer can reload its own state.
    init(service: any PluginActionServicing, pluginID: String, query: ActionsQuery,
         entry: PluginDeliveryContext? = nil, onCompleted: (@MainActor (ActionResult) -> Void)? = nil) {
        self.service = service
        self.pluginID = pluginID
        self.query = query
        self.entry = entry
        self.onCompleted = onCompleted
    }

    func load() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            actions = try await service.offeredActions(pluginID: pluginID, query: query)
            loadFailed = false
            await refreshCheckState()
        } catch {
            if error is CancellationError { return }
            actions = []
            loadFailed = true
            // A failed offer must not hide an uncertain hold the person can release.
            await refreshCheckState()
        }
    }

    func invoke(_ action: ActionDescriptor) async {
        guard action.enabled, runningActionID == nil else { return }
        runningActionID = action.id
        result = nil
        var completed: ActionResult?
        do {
            let outcome = try await service.invoke(pluginID: pluginID, query: query, actionID: action.id, entry: entry)
            result = PluginActionResultPresentation(result: outcome)
            completed = outcome
        } catch {
            result = PluginActionResultPresentation(failure: error)
        }
        runningActionID = nil
        await refreshCheckState()
        if let completed { onCompleted?(completed) }
    }

    func dismissResult() { result = nil }

    /// Only source-level actions (no entry) can leave the server-wide hold this releases; an entry action's
    /// uncertain hold is released from that series' sync review.
    func refreshCheckState() async {
        guard entry == nil else { return }
        do {
            needsServerCheck = try await service.serverNeedsCheck(pluginID: pluginID)
        } catch PluginActionFailure.scopeChanged {
            needsServerCheck = false
        } catch {
            return
        }
    }

    func acknowledgeUnknownOutcome() async {
        guard needsServerCheck, !isReleasingOutcome else { return }
        isReleasingOutcome = true
        defer { isReleasingOutcome = false }
        do {
            try await service.acknowledgeUnknownOutcome(pluginID: pluginID)
            result = .releasedAfterCheck
            needsServerCheck = false
        } catch {
            if let failure = PluginActionResultPresentation(failure: error) { result = failure }
            await refreshCheckState()
        }
    }
}
