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
        } catch {
            if error is CancellationError { return }
            actions = []
            loadFailed = true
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
        if let completed { onCompleted?(completed) }
    }

    func dismissResult() { result = nil }
}
