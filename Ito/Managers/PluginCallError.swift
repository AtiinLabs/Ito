import Foundation
import ito_runner

/// A failed plugin call, described for people. Runner errors become this where the app calls a
/// plugin (see `pluginCall`), so every screen that shows an error shows the same wording.
struct PluginCallError: LocalizedError, Equatable {
    enum Kind: Equatable {
        /// The plugin reported the failure; `message` is its own text.
        case reported
        /// The plugin needs settings it doesn't have, or its credentials were rejected: the way
        /// out is the plugin's settings. `message` is its own text.
        case needsSettings
        /// The source needs the user to sign in on its website. `message` is its own text.
        case needsLogin
        /// The plugin stopped part-way (a trap or a bad memory access). Reload it before calling
        /// it again: its state may be inconsistent.
        case crashed
        /// The plugin sent data this version of Ito can't read.
        case incompatible
        /// Something Ito provides to the plugin failed, such as the network or the web view.
        case host
    }

    let kind: Kind
    let message: String

    var errorDescription: String? { message }

    init(kind: Kind, message: String) {
        self.kind = kind
        self.message = message
    }

    init(_ error: ItoError) {
        switch error {
        case .pluginFailed(_, let reason, _) where reason.map(Self.isSDKDecodingFailure) == true:
            self.init(kind: .incompatible, message: Self.incompatibleMessage)
        case .pluginFailed(_, let reason, .needsLogin):
            let message = reason?.isEmpty == false ? Self.pluginMessage(reason) : String(localized: "Sign in to this source to continue.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            self.init(kind: .needsLogin, message: message)
        case .pluginFailed(_, _, .contractViolation):
            self.init(kind: .incompatible, message: Self.incompatibleMessage)
        case .pluginFailed(_, let reason, let category):
            let kind: Kind = category == .needsSetup || category == .unauthorized ? .needsSettings : .reported
            self.init(kind: kind, message: Self.pluginMessage(reason))
        case .wasmTrap, .memoryOutOfBounds:
            self.init(kind: .crashed, message: String(localized: "The source stopped unexpectedly. Try again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale))
        case .postcardDecodingError, .postcardEncodingError, .controlContractViolation, .catalogContractViolation,
             .chapterEditionsViolation, .envelopeContractViolation:
            self.init(kind: .incompatible, message: Self.incompatibleMessage)
        case .requiresNewerHost, .unsupportedABI:
            // Only raised while loading, where PluginManager turns them into a PluginIncompatibility; mapped here
            // for completeness, in the same direction.
            let refusal = PluginIncompatibility.loading(error) ?? .requiresNewerApp(minimumAppVersion: nil)
            self.init(kind: .incompatible, message: refusal.message)
        case .networkPolicy(.deferred(.offline)), .networkPolicy(.deferred(.unknownPath)):
            self.init(kind: .host, message: String(localized: "Check your internet connection or try again later.", bundle: AppLocalization.bundle, locale: AppLocalization.locale))
        case .networkPolicy(.sourceAuthorizationFailure):
            self.init(
                kind: .needsSettings,
                message: String(localized: "The server or account settings changed, or are incomplete.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
            )
        case .exportTimedOut:
            self.init(kind: .host, message: String(
                localized: "The source took too long to respond. It may have changed the server. Check its status before trying again.",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "Error: a plugin operation timed out and a remote write may already have happened"
            ))
        case .hostCallTimedOut(.net), .hostCallTimedOut(.protectedSource):
            // A watchdog timeout, not a server error the source reported and not a crash: the runner
            // stays usable, so this never asks for a reload.
            self.init(kind: .host, message: String(
                localized: "The source took too long to respond. Try again.",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "Error: a network request the source made did not finish in time"
            ))
        case .hostCallTimedOut(.webview):
            self.init(kind: .host, message: String(
                localized: "The source's web page took too long to respond. Try again.",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "Error: a web page the source loaded did not respond in time"
            ))
        case .networkPolicy, .reloadDuringActiveExport, .pluginReloaded:
            self.init(kind: .host, message: String(localized: "The source couldn't complete this request.", bundle: AppLocalization.bundle, locale: AppLocalization.locale))
        case .hostModuleError(let domain, let message):
            self.init(kind: .host, message: domain == "webview" ? String(localized: "The source's web page failed: \(message)", bundle: AppLocalization.bundle, locale: AppLocalization.locale) : message)
        }
    }

    /// `error` as a `PluginCallError` when it came from the runner; other errors (cancellation,
    /// URL errors) are returned unchanged.
    static func wrapping(_ error: any Error) -> any Error {
        guard let error = error as? ItoError else { return error }
        return PluginCallError(error)
    }

    private static var incompatibleMessage: String {
        String(localized: "The source sent something this version of Ito can't read. Update the source or Ito.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
    }

    /// The plugin couldn't read what Ito sent or encode its answer: the plugin and Ito disagree on
    /// the data format, so it's a version mismatch rather than something the plugin said.
    private static func isSDKDecodingFailure(_ reason: String) -> Bool {
        reason.hasPrefix("Deserialization error: ")
            || reason.hasPrefix("Serialization error: ")
            || reason.hasPrefix("Postcard decoding error in ")
    }

    /// The SDK formats a plugin's own message as "Host error: <message>"; other reasons
    /// ("Network error: …") are shown as the plugin gave them.
    private static func pluginMessage(_ reason: String?) -> String {
        guard let reason, !reason.isEmpty else {
            return String(localized: "The source couldn't complete this request.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        }
        let hostPrefix = "Host error: "
        return reason.hasPrefix(hostPrefix) ? String(reason.dropFirst(hostPrefix.count)) : reason
    }
}

/// Runs a plugin call so that runner failures come out as `PluginCallError`.
func pluginCall<T>(
    isolation: isolated (any Actor)? = #isolation,
    _ operation: () async throws -> T
) async throws -> T {
    do {
        return try await operation()
    } catch {
        throw PluginCallError.wrapping(error)
    }
}
