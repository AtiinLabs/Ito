import Foundation
import ito_runner

/// Truthful, host-owned wording for an action's terminal outcome. Plugin text is carried
/// separately as data and is never interpreted, logged or joined into a translated sentence.
nonisolated struct PluginActionResultPresentation: Equatable, Sendable {
    enum Tone: Equatable, Sendable { case success, neutral, warning, error }

    let tone: Tone
    let title: String
    let explanation: String
    /// Plugin-supplied display text. Data only.
    let pluginMessage: String?

    /// Started, partial and unconfirmed outcomes leave server state to be read again; offer "Check Status".
    let suggestsStatusCheck: Bool

    var symbolName: String {
        switch tone {
        case .success: return "checkmark.circle.fill"
        case .neutral: return "info.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.circle.fill"
        }
    }

    init(tone: Tone, title: String, explanation: String, pluginMessage: String? = nil, unsettled: Bool = false) {
        self.tone = tone
        self.title = title
        self.explanation = explanation
        self.suggestsStatusCheck = unsettled
        let trimmed = pluginMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.pluginMessage = (trimmed?.isEmpty ?? true) ? nil : trimmed
    }

    /// HTTP 200, an upload or a started job is never presented as server success.
    init(result: ActionResult) {
        switch result.outcome {
        case .done:
            self.init(tone: .success, title: String(localized: "Completed"),
                      explanation: String(localized: "The server reported that this finished."),
                      pluginMessage: result.message)
        case .noChange:
            self.init(tone: .neutral, title: String(localized: "No changes"),
                      explanation: String(localized: "The server reported that nothing needed to change."),
                      pluginMessage: result.message)
        case .started:
            self.init(tone: .neutral, title: String(localized: "Started on the server"),
                      explanation: String(localized: "The server accepted the request and may still be working. It hasn't reported that it finished. Closing this screen doesn't cancel or undo it."),
                      pluginMessage: result.message, unsettled: true)
        case .partial(let succeeded, let failed, _):
            self.init(tone: .warning, title: String(localized: "Partly completed"),
                      explanation: String(localized: "\(succeeded) succeeded and \(failed) failed. Changes that succeeded stay in place."),
                      pluginMessage: result.message, unsettled: true)
        case .needsHostStep, .unknown:
            self.init(tone: .warning, title: String(localized: "Result not confirmed"),
                      explanation: String(localized: "Ito couldn't confirm what the server did. It may still be running or may have finished. Check its current state; Ito doesn't roll back or resend anything on its own."),
                      pluginMessage: nil, unsettled: true)
        }
    }

    /// Nil when the user cancelled: cancellation is not an error and leaves no banner.
    init?(failure error: Error) {
        if error is CancellationError { return nil }
        guard let failure = error as? PluginActionFailure else {
            self.init(tone: .error, title: String(localized: "Action couldn't be completed"),
                      explanation: String(localized: "Something went wrong. Refresh to see the server's current state."))
            return
        }
        switch failure {
        case .cancelled:
            return nil
        case .scopeChanged, .expired:
            self.init(tone: .warning, title: String(localized: "Server or account changed"),
                      explanation: String(localized: "Reload this page, then try the action again."))
        case .unknownMutationOutcome:
            self.init(tone: .warning, title: String(localized: "Result not confirmed"),
                      explanation: String(localized: "The request may have reached the server. It may still be running or may have finished. Check its current state before trying again; Ito doesn't roll back or resend anything on its own."),
                      unsettled: true)
        case .busy:
            self.init(tone: .neutral, title: String(localized: "Another action is running"),
                      explanation: String(localized: "Wait for it to finish, then try again."))
        case .policyDenied, .unavailable:
            self.init(tone: .error, title: String(localized: "Action not available"),
                      explanation: String(localized: "This action isn't available for this server right now."))
        case .invalidInput:
            self.init(tone: .error, title: String(localized: "Check your entries"),
                      explanation: String(localized: "The server can't accept the values you entered. Nothing was sent."))
        case .sizeLimit, .diskCapacity:
            self.init(tone: .error, title: String(localized: "File too large or not enough space"),
                      explanation: String(localized: "Choose a smaller file or free up storage on this device."))
        case .transport:
            self.init(tone: .error, title: String(localized: "Couldn't reach the server"),
                      explanation: String(localized: "Check the connection and refresh to see the server's current state."))
        case .invalidResponse, .invalidCallback, .replay:
            self.init(tone: .error, title: String(localized: "Unexpected response"),
                      explanation: String(localized: "The server's answer couldn't be used. Refresh to see its current state."))
        }
    }
}
