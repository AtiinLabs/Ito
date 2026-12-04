import Foundation
import UIKit
import WebKit

@MainActor
protocol NotificationAuthorizationRequesting: AnyObject {
    func requestPermission() async -> Bool
}

extension NotificationManager: NotificationAuthorizationRequesting {}

@MainActor
protocol ApplicationSettingsOpening: AnyObject {
    func openApplicationSettings() async -> Bool
}

@MainActor
final class SystemApplicationSettingsOpener: ApplicationSettingsOpening {
    func openApplicationSettings() async -> Bool {
        guard let url = URL(string: UIApplication.openSettingsURLString) else {
            return false
        }
        return await withCheckedContinuation { continuation in
            UIApplication.shared.open(url, options: [:]) { opened in
                continuation.resume(returning: opened)
            }
        }
    }
}

@MainActor
protocol SettingsStorageAccessing: AnyObject {
    var currentCacheSizeBytes: Int? { get }

    func refreshCacheSize() async
    func clearCache() async
    func formatBytes(_ bytes: Int) -> String
}

extension StorageManager: SettingsStorageAccessing {}

@MainActor
protocol ClipboardWriting: AnyObject {
    func write(_ text: String) throws
}

@MainActor
final class SystemClipboardWriter: ClipboardWriting {
    func write(_ text: String) throws {
        UIPasteboard.general.string = text
    }
}

enum DebugLogMessage: Equatable {
    case copied
}

@MainActor
protocol DebugLogMessagePresenting: AnyObject {
    func present(_ message: DebugLogMessage)
}

@MainActor
final class AppMessageDebugLogMessagePresenter: DebugLogMessagePresenting {
    private let messageCenter: AppMessageCenter

    init(messageCenter: AppMessageCenter) {
        self.messageCenter = messageCenter
    }

    func present(_ message: DebugLogMessage) {
        switch message {
        case .copied:
            messageCenter.publish(.debugLogsCopied)
        }
    }
}

@MainActor
protocol SiteDataClearing: AnyObject {
    func clearSiteData() async throws
}

@MainActor
final class SystemSiteDataClearer: SiteDataClearing {
    private let pluginCookies: PluginCookieJar?
    private let pluginTokens: PluginSecretStore?
    private let websites: SourceWebsiteContexts
    private let derivedMaterialCache: DerivedMaterialCache?
    private let verification: SourceVerificationCoordinator?
    /// `pluginCookies` and `pluginTokens` hold the sources' sign-in cookies and the tokens they
    /// stored, cleared with the rest: sources need signing in again afterwards.
    init(
        pluginCookies: PluginCookieJar? = nil, pluginTokens: PluginSecretStore? = nil,
        websites: SourceWebsiteContexts, derivedMaterialCache: DerivedMaterialCache? = nil,
        verification: SourceVerificationCoordinator? = nil
    ) {
        self.pluginCookies = pluginCookies
        self.pluginTokens = pluginTokens
        self.websites = websites
        self.derivedMaterialCache = derivedMaterialCache
        self.verification = verification
    }

    func clearSiteData() async throws {
        // Revoke in-memory protected leases before starting any asynchronous deletion.
        derivedMaterialCache?.beginClearing()
        verification?.beginClearing()
        websites.beginClearing()
        defer {
            websites.endClearing()
            derivedMaterialCache?.endClearing()
            verification?.endClearing()
        }
        await websites.clear()
        if let cookies = HTTPCookieStorage.shared.cookies {
            for cookie in cookies {
                HTTPCookieStorage.shared.deleteCookie(cookie)
            }
        }
        try pluginCookies?.removeEveryPlugin()
        try pluginTokens?.removeAll()
        await withCheckedContinuation { continuation in
            WKWebsiteDataStore.default().removeData(
                ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                modifiedSince: .distantPast
            ) {
                continuation.resume()
            }
        }
    }
}

@MainActor
struct PreparedSettingsDependencies {
    let settingsStore: AppSettingsStore
    let notificationAuthorization: any NotificationAuthorizationRequesting
    let applicationSettingsOpener: any ApplicationSettingsOpening
    let storageAccess: any SettingsStorageAccessing
    let discordRPCManager: DiscordRPCManager
    let logReader: any DebugLogReading
    let clipboardWriter: any ClipboardWriting
    let siteDataClearer: any SiteDataClearing
}
