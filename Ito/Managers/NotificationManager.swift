import OSLog
import Foundation
import UserNotifications
import UIKit
import Combine

/// What an attention notification of an automatic download rule is valid for. A rule that was edited, replaced or
/// turned off no longer matches it, so the notification is removed.
nonisolated struct SubscriptionAttentionPayload: Sendable, Equatable {
    let subscriptionId: String
    let incarnation: Int64
    let configGeneration: Int64
}

/// One attention notification the system still shows.
nonisolated struct DeliveredAttentionNotification: Sendable, Equatable {
    let identifier: String
    let payload: SubscriptionAttentionPayload
}

/// The parts of the system notification settings `NotificationManager` uses.
nonisolated protocol NotificationSystem: Sendable {
    /// Whether the app may post notifications (authorized or provisional).
    nonisolated func isAuthorized() async -> Bool
    /// Sets the number on the app icon.
    nonisolated func setIconBadgeCount(_ count: Int) async
    /// Posts one attention notification now. A notification posted with the same identifier replaces the earlier one.
    nonisolated func add(
        identifier: String, title: String, body: String, threadIdentifier: String, payload: SubscriptionAttentionPayload
    ) async throws
    nonisolated func removeDelivered(identifiers: [String]) async
    nonisolated func removePending(identifiers: [String]) async
    /// The attention notifications of automatic downloads the system still shows.
    nonisolated func deliveredAttention() async -> [DeliveredAttentionNotification]
}

nonisolated struct UserNotificationSystem: NotificationSystem {
    static let attentionIdentifierPrefix = "ito.subscription.attention."

    nonisolated func isAuthorized() async -> Bool {
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        return status == .authorized || status == .provisional
    }

    nonisolated func setIconBadgeCount(_ count: Int) async {
        if #available(iOS 16.0, *) {
            try? await UNUserNotificationCenter.current().setBadgeCount(count)
        } else {
            await MainActor.run { UIApplication.shared.applicationIconBadgeNumber = count }
        }
    }

    nonisolated func add(
        identifier: String, title: String, body: String, threadIdentifier: String, payload: SubscriptionAttentionPayload
    ) async throws {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.threadIdentifier = threadIdentifier
        content.sound = .default
        content.userInfo = [
            "subscriptionId": payload.subscriptionId,
            "incarnation": NSNumber(value: payload.incarnation),
            "configGeneration": NSNumber(value: payload.configGeneration)
        ]
        try await UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        )
    }

    nonisolated func removeDelivered(identifiers: [String]) async {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    nonisolated func removePending(identifiers: [String]) async {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    nonisolated func deliveredAttention() async -> [DeliveredAttentionNotification] {
        await UNUserNotificationCenter.current().deliveredNotifications().compactMap { notification in
            let info = notification.request.content.userInfo
            guard notification.request.identifier.hasPrefix(Self.attentionIdentifierPrefix),
                  let id = info["subscriptionId"] as? String,
                  let incarnation = (info["incarnation"] as? NSNumber)?.int64Value,
                  let generation = (info["configGeneration"] as? NSNumber)?.int64Value else { return nil }
            return DeliveredAttentionNotification(
                identifier: notification.request.identifier,
                payload: SubscriptionAttentionPayload(
                    subscriptionId: id, incarnation: incarnation, configGeneration: generation
                )
            )
        }
    }
}

@MainActor
public class NotificationManager: ObservableObject {
    @Published public private(set) var isAuthorized = false
    private var settingsStore: AppSettingsStore?
    private weak var updateManager: UpdateManager?
    private let system: any NotificationSystem
    private var iconBadgeSubscription: AnyCancellable?
    /// Icon badge writes run one after another, so an older count never lands last.
    private var iconBadgeWrite: Task<Void, Never>?

    init(system: any NotificationSystem = UserNotificationSystem()) {
        self.system = system
        Task {
            await checkStatus()
        }
    }

    func configure(settingsStore: AppSettingsStore) {
        self.settingsStore = settingsStore
    }

    /// Keeps the app icon badge equal to the Library's unacknowledged edition/episode updates.
    func configure(updateManager: UpdateManager) {
        self.updateManager = updateManager
        iconBadgeSubscription = $isAuthorized
            .combineLatest(updateManager.libraryBadgeCountsPublisher.map { $0.values.reduce(0, +) })
            .filter { isAuthorized, _ in isAuthorized }
            .map { _, unread in unread }
            .removeDuplicates()
            .sink { [weak self] unread in
                self?.setIconBadge(unread)
            }
    }

    private func setIconBadge(_ count: Int) {
        let previous = iconBadgeWrite
        let system = system
        iconBadgeWrite = Task {
            await previous?.value
            await system.setIconBadgeCount(count)
        }
    }

    public func requestPermission() async -> Bool {
        let center = UNUserNotificationCenter.current()
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
            self.isAuthorized = granted
            return granted
        } catch {
            AppLogger.general.error("Failed to request notification permission: \(error)")
            return false
        }
    }

    public func checkStatus() async {
        isAuthorized = await system.isAuthorized()
    }

    /// Dispatch a summary notification for updated library items
    /// Highlights standard HIG patterns for communication
    public func dispatchUpdateSummary(updatedItems: [(LibraryItem, Int)]) async {
        guard isAuthorized else { return }
        guard !updatedItems.isEmpty else { return }

        // Check user settings for notifications
        guard settingsStore?.updateNotifications == true else { return }

        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()

        if updatedItems.count == 1 {
            let item = updatedItems[0].0
            let chapters = updatedItems[0].1
            content.title = String(localized: "New Update", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            content.body = item.isAnime
                ? String(localized: "\(item.title) has \(chapters) new episodes.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
                : String(localized: "\(item.title) has \(chapters) new editions.", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Manga/novel update-count heuristic: exact uploads, possibly alternate translations, not unique logical chapters.")
        } else {
            content.title = String(localized: "Library Updates", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            let itemsString = ListFormatter.localizedString(byJoining: updatedItems.prefix(2).map { $0.0.title })
            content.body = String(localized: "\(updatedItems.count) titles have new updates, including \(itemsString)", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            content.threadIdentifier = "LibraryUpdates"
        }

        content.sound = .default

        // Use UIApplication to set badge if modifying outside of notifications too,
        // but here we just bundle it with the push notification response.
        let totalUnread = updateManager?.totalBadgeCount ?? 0
        content.badge = NSNumber(value: totalUnread)

        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil // Deliver immediately
        )

        do {
            try await center.add(request)
        } catch {
            AppLogger.general.error("Failed to schedule local notification: \(error)")
        }
    }
}
