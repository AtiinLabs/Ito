import Combine
import XCTest
@testable import Ito

@MainActor
final class TrackerManagerProgressDispatchTests: XCTestCase {
    func testClosedContinuationPolicyStopsAfterAlreadyAdmittedProviderReturns() async {
        let order = ProgressDispatchOrder()
        let first = ControllableProgressTracker(identifier: "first", order: order)
        let second = ControllableProgressTracker(identifier: "second", order: order)
        first.suspendUpdate = true
        var mayContinue = true

        let dispatch = Task {
            await TrackerManager.dispatchProgress(
                progress: 80,
                mappings: ["first": "remote-first", "second": "remote-second"],
                providers: [first, second],
                shouldContinue: { mayContinue }
            )
        }
        await first.waitUntilStarted()
        mayContinue = false
        first.releaseUpdate()
        await dispatch.value

        XCTAssertEqual(order.providers, ["first"])
        XCTAssertEqual(first.updates.map(\.mediaID), ["remote-first"])
        XCTAssertTrue(second.updates.isEmpty)
    }

    func testActiveContinuationPolicyDispatchesAuthenticatedProvidersInOrder() async {
        let order = ProgressDispatchOrder()
        let first = ControllableProgressTracker(identifier: "first", order: order)
        let second = ControllableProgressTracker(identifier: "second", order: order)

        await TrackerManager.dispatchProgress(
            progress: 35,
            mappings: ["first": "remote-first", "second": "remote-second"],
            providers: [first, second],
            shouldContinue: { true }
        )

        XCTAssertEqual(order.providers, ["first", "second"])
        XCTAssertEqual(first.updates.map(\.mediaID), ["remote-first"])
        XCTAssertEqual(second.updates.map(\.mediaID), ["remote-second"])
    }
}

@MainActor
private final class ProgressDispatchOrder {
    private(set) var providers: [String] = []

    func record(_ provider: String) {
        providers.append(provider)
    }
}

@MainActor
private final class ControllableProgressTracker: ObservableObject, TrackerProvider {
    struct Update {
        let mediaID: String
        let progress: Int?
        let status: String?
    }

    let identifier: String
    let name: String
    let order: ProgressDispatchOrder
    @Published private(set) var isAuthenticated = true
    var username: String? { nil }
    var tracksAnime: Bool { true }
    var suspendUpdate = false
    private(set) var updates: [Update] = []
    private var pendingUpdate: CheckedContinuation<Void, Never>?
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var started = false

    init(identifier: String, order: ProgressDispatchOrder) {
        self.identifier = identifier
        self.name = identifier
        self.order = order
    }

    func authenticate(using oauthManager: OAuthManager) async throws {}
    func logout() async throws {}
    func searchMedia(title: String, isAnime: Bool) async throws -> [TrackerMedia] { [] }

    func updateProgress(mediaId: String, progress: Int?, status: String?) async throws {
        order.record(identifier)
        updates.append(Update(mediaID: mediaId, progress: progress, status: status))
        started = true
        startWaiter?.resume()
        startWaiter = nil
        guard suspendUpdate else { return }
        await withCheckedContinuation { pendingUpdate = $0 }
    }

    func getMediaListEntry(mediaId: String) async throws -> TrackerMediaEntry? { nil }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { startWaiter = $0 }
    }

    func releaseUpdate() {
        pendingUpdate?.resume()
        pendingUpdate = nil
    }
}
