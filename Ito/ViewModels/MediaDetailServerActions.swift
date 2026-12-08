import Combine
import Foundation
import ito_runner

/// The series a server action addresses, read fresh from the screen each time it is needed.
struct MediaDetailServerActionsSubject: Equatable {
    let pluginID: String
    let identity: MediaIdentity
    let mediaKey: String
    let kind: MediaKindWire
    let inLibrary: Bool
    /// The series' chapters in reading order.
    let chapters: [ChapterRef]
}

@MainActor
protocol MediaDetailServerActionsHost: AnyObject {
    /// Nil while the screen has no series to address.
    var serverActionsSubject: MediaDetailServerActionsSubject? { get }
    func serverActionsPresent(_ message: MediaDetailMessage)
    /// Reloads the series from its source. True when the reload produced fresh content.
    func serverActionsReload() async -> Bool
}

/// What a server action is aimed at. Chapter targets carry the exact chapter keys.
enum MediaDetailServerTarget: Equatable {
    case entry
    case chapter(String)
    case chapters([String])
}

/// The actions the server offered for one target, shown for the user to choose from.
struct MediaDetailServerActionPicker: Identifiable, Equatable {
    let id = UUID()
    let target: MediaDetailServerTarget
    let actions: [ActionDescriptor]
}

/// A repeat of one action for the chapters that failed. Runs through the same fresh offer and confirmation as any action.
struct MediaDetailServerRetry: Equatable {
    let actionID: String
    let target: MediaDetailServerTarget
}

enum MediaDetailServerActionBanner: Equatable {
    /// Some items finished and some failed. Nothing was undone.
    case partial(succeeded: Int, failed: Int, retry: MediaDetailServerRetry?)
    /// The result could not be confirmed. Server actions stay locked until the status is checked.
    case unconfirmed
}

/// Server-side chapter actions of one series screen: what the server offers, the user's choice, and the
/// truthful result. Device operations never run through here, and the service owns every confirmation.
@MainActor
final class MediaDetailServerActions: ObservableObject {
    /// Entry actions for the title menu. Empty when the source offers none or the offer could not be loaded.
    @Published private(set) var entryActions: [ActionDescriptor] = []
    /// Whether the source answered an offer at all, which is what shows the chapter menu's server entry. A source
    /// without the actions feature, or whose offer failed, leaves every server surface hidden.
    @Published private(set) var sourceSupportsActions = false
    /// Whether the source offers actions on chapters, which is what makes selection mode available.
    @Published private(set) var offersChapterActions = false
    @Published private(set) var isSelecting = false
    @Published private(set) var selectedKeys: Set<String> = []
    @Published private(set) var picker: MediaDetailServerActionPicker?
    @Published private(set) var isBusy = false
    @Published private(set) var banner: MediaDetailServerActionBanner?

    weak var host: (any MediaDetailServerActionsHost)?
    private let service: any PluginActionServicing
    private let state: any MediaDetailServerStateReading
    private var generation = 0

    init(service: any PluginActionServicing, state: any MediaDetailServerStateReading) {
        self.service = service
        self.state = state
    }

    /// Whether a new server action may start now. An unconfirmed result locks them until the status is checked.
    var canStartAction: Bool {
        !isBusy && banner != .unconfirmed
    }

    // MARK: Offers

    /// Loads what the source offers on the series and on its chapters. A source without actions is the normal
    /// case, so a failed load only leaves the surfaces hidden.
    func probe() async {
        guard let subject = host?.serverActionsSubject else { return }
        generation &+= 1
        let probeGeneration = generation
        let entryOffer = try? await service.offeredActions(
            pluginID: subject.pluginID,
            query: ActionsQuery(
                target: .entry(entry: EntryRef(kind: subject.kind, key: subject.mediaKey)),
                inLibrary: subject.inLibrary
            )
        )
        guard probeGeneration == generation else { return }
        entryActions = entryOffer ?? []
        sourceSupportsActions = entryOffer != nil
        guard entryOffer != nil, let first = subject.chapters.first else {
            offersChapterActions = false
            return
        }
        // One chapter is enough to learn whether the source offers chapter actions at all; the real offer is
        // loaded for the exact chapters when the user asks.
        let chapterOffer = try? await service.offeredActions(
            pluginID: subject.pluginID,
            query: ActionsQuery(
                target: .chapters(entry: EntryRef(kind: subject.kind, key: subject.mediaKey), chapters: [first]),
                inLibrary: subject.inLibrary
            )
        )
        guard probeGeneration == generation else { return }
        offersChapterActions = chapterOffer?.isEmpty == false
        if !offersChapterActions { endSelection() }
    }

    /// Loads the actions the server offers for exactly this target and shows them for choosing.
    func chooseActions(for target: MediaDetailServerTarget) async {
        guard canStartAction, let host, let subject = host.serverActionsSubject else { return }
        guard let query = makeQuery(target, subject) else {
            host.serverActionsPresent(.serverActionsLoadFailed)
            return
        }
        isBusy = true
        defer { isBusy = false }
        do {
            guard try await state.boundContext(media: subject.identity, mediaKey: subject.mediaKey) != nil else {
                host.serverActionsPresent(.serverActionsNotBound)
                return
            }
            let offered = try await service.offeredActions(pluginID: subject.pluginID, query: query)
            guard host.serverActionsSubject?.identity == subject.identity else { return }
            if offered.isEmpty {
                host.serverActionsPresent(.serverActionsNoneOffered)
            } else {
                picker = MediaDetailServerActionPicker(target: target, actions: offered)
            }
        } catch {
            host.serverActionsPresent(.serverActionsLoadFailed)
        }
    }

    func dismissPicker() {
        picker = nil
    }

    // MARK: Running

    /// Runs one action the user chose. The service freshly loads its definition, collects inputs and asks for
    /// confirmation before anything is sent.
    func perform(actionID: String, target: MediaDetailServerTarget) async {
        picker = nil
        await run(actionID: actionID, target: target)
    }

    /// Repeats the failed part of a partly finished action.
    func retryFailed() async {
        guard case let .partial(_, _, retry?) = banner else { return }
        await run(actionID: retry.actionID, target: retry.target)
    }

    /// Reloads the series so the user can see what the server now holds, then lets server actions run again.
    /// A reload that fails keeps them locked.
    func checkStatus() async {
        guard banner == .unconfirmed, !isBusy, let host else { return }
        isBusy = true
        defer { isBusy = false }
        if await host.serverActionsReload() {
            banner = nil
        }
    }

    func dismissBanner() {
        if case .partial = banner { banner = nil }
    }

    private func run(actionID: String, target: MediaDetailServerTarget) async {
        guard canStartAction, let host, let subject = host.serverActionsSubject else { return }
        guard let query = makeQuery(target, subject) else {
            host.serverActionsPresent(.serverActionsLoadFailed)
            return
        }
        isBusy = true
        let runGeneration = generation
        defer { isBusy = false }
        let context: PluginDeliveryContext?
        do {
            context = try await state.boundContext(media: subject.identity, mediaKey: subject.mediaKey)
        } catch {
            host.serverActionsPresent(.serverActionsLoadFailed)
            return
        }
        guard let context else {
            host.serverActionsPresent(.serverActionsNotBound)
            return
        }
        let result: ActionResult
        do {
            result = try await service.invoke(
                pluginID: subject.pluginID, query: query, actionID: actionID, entry: context
            )
        } catch {
            // Neither a refusal nor a cancellation proves the server did not act.
            host.serverActionsPresent(.serverActionNotFinished)
            return
        }
        let screenStillShowsSeries = runGeneration == generation
            && host.serverActionsSubject?.identity == subject.identity
        await apply(result, actionID: actionID, target: target, showsResult: screenStillShowsSeries)
    }

    private func apply(
        _ result: ActionResult,
        actionID: String,
        target: MediaDetailServerTarget,
        showsResult: Bool
    ) async {
        guard let host else { return }
        var effectsAreTrusted = true
        var finished = false
        switch result.outcome {
        case .done:
            host.serverActionsPresent(.serverActionDone)
            finished = true
            if showsResult { banner = nil }
        case .noChange:
            host.serverActionsPresent(.serverActionNoChange)
            finished = true
            if showsResult { banner = nil }
        case .started:
            host.serverActionsPresent(.serverActionStarted)
            finished = true
            if showsResult { banner = nil }
        case let .partial(succeeded, failed, failures):
            host.serverActionsPresent(.serverActionPartial(succeeded: Int(succeeded), failed: Int(failed)))
            if showsResult {
                banner = .partial(
                    succeeded: Int(succeeded),
                    failed: Int(failed),
                    retry: retry(actionID: actionID, target: target, failed: Int(failed), failures: failures)
                )
            }
        case .needsHostStep, .unknown:
            // A result that could not be confirmed says nothing reliable about what changed.
            effectsAreTrusted = false
            host.serverActionsPresent(.serverActionUnknown)
            if showsResult { banner = .unconfirmed }
        }
        guard showsResult else { return }
        if finished, target != .entry { endSelection() }
        if effectsAreTrusted, result.effects.contains(where: { $0 == .reloadEntry || $0 == .reloadChapters }) {
            _ = await host.serverActionsReload()
        }
        if target == .entry, banner != .unconfirmed {
            await probe()
        }
    }

    /// Offers a retry only when the failures name exactly chapters of this action's own target.
    private func retry(
        actionID: String,
        target: MediaDetailServerTarget,
        failed: Int,
        failures: [ItemFailure]
    ) -> MediaDetailServerRetry? {
        let attempted: [String]
        switch target {
        case .entry: return nil
        case .chapter(let key): attempted = [key]
        case .chapters(let keys): attempted = keys
        }
        let failedKeys = Set(failures.map(\.id))
        guard failed > 0, failedKeys.count == failed, failures.count == failed,
              failedKeys.isSubset(of: Set(attempted)) else { return nil }
        let ordered = attempted.filter { failedKeys.contains($0) }
        return MediaDetailServerRetry(
            actionID: actionID,
            target: ordered.count == 1 ? .chapter(ordered[0]) : .chapters(ordered)
        )
    }

    // MARK: Selection

    func beginSelection() {
        guard offersChapterActions else { return }
        isSelecting = true
    }

    func endSelection() {
        isSelecting = false
        selectedKeys = []
        picker = nil
    }

    func toggleSelection(_ key: String) {
        guard isSelecting else { return }
        if selectedKeys.contains(key) {
            selectedKeys.remove(key)
        } else {
            selectedKeys.insert(key)
        }
    }

    func selectAll(_ keys: [String]) {
        guard isSelecting else { return }
        selectedKeys = Set(keys)
    }

    func clearSelection() {
        selectedKeys = []
    }

    /// Drops selected chapters the series no longer lists, so the exact set sent is always the set shown.
    func prune(toListed keys: Set<String>) {
        let kept = selectedKeys.intersection(keys)
        if kept != selectedKeys { selectedKeys = kept }
    }

    /// The screen moved to another series: nothing offered, selected or reported for the old one carries over.
    func reset() {
        generation &+= 1
        entryActions = []
        sourceSupportsActions = false
        offersChapterActions = false
        banner = nil
        endSelection()
    }

    // MARK: Queries

    private func makeQuery(_ target: MediaDetailServerTarget, _ subject: MediaDetailServerActionsSubject) -> ActionsQuery? {
        let entry = EntryRef(kind: subject.kind, key: subject.mediaKey)
        switch target {
        case .entry:
            return ActionsQuery(target: .entry(entry: entry), inLibrary: subject.inLibrary)
        case .chapter(let key):
            guard let ref = subject.chapters.first(where: { $0.key == key }) else { return nil }
            return ActionsQuery(target: .chapter(entry: entry, chapter: ref), inLibrary: subject.inLibrary)
        case .chapters(let keys):
            let wanted = Set(keys)
            let refs = subject.chapters.filter { wanted.contains($0.key) }
            guard !refs.isEmpty, Set(refs.map(\.key)) == wanted else { return nil }
            return ActionsQuery(target: .chapters(entry: entry, chapters: refs), inLibrary: subject.inLibrary)
        }
    }
}
