import Foundation

/// Turns an install error into the one line of cause the onboarding list shows under "Couldn’t install <Name>."
///
/// Only errors with a known, user-safe meaning get a cause. Anything else maps to nil so the list shows just the
/// first line: an unknown error's `localizedDescription` can carry a URL, a file path or database text.
nonisolated enum OnboardingInstallFailure {
    /// How an install attempt ended when it did not succeed.
    enum Outcome: Equatable {
        /// The user stopped it. Not a failure: the list returns to the choice with the selection kept.
        case cancelled
        /// It failed. `cause` is a localized sentence for known errors and nil for unknown ones.
        case failed(cause: String?)
    }

    /// The localized cause of `error`, or nil when it is not one this screen explains.
    static func cause(for error: Error) -> String? {
        switch error {
        case let incompatibility as PluginIncompatibility:
            return incompatibility.message
        case let installation as RepositoryPackageInstallationError:
            return installation.errorDescription
        case let inspection as PluginPackageInspectionError:
            return inspection.errorDescription
        case let urlError as URLError:
            return cause(for: urlError)
        default:
            return nil
        }
    }

    /// Classifies a thrown install error. `cancelRequested` says whether the person asked to stop: a cancellation
    /// that nobody asked for (the system cancelled the request) is a failure with no known cause.
    static func outcome(for error: Error, cancelRequested: Bool) -> Outcome {
        if error is CancellationError {
            return .cancelled
        }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return cancelRequested ? .cancelled : .failed(cause: nil)
        }
        return .failed(cause: cause(for: error))
    }

    private static func cause(for error: URLError) -> String? {
        switch error.code {
        case .cannotDecodeRawData:
            // The downloaded file's SHA-256 did not match the index.
            return String(
                localized: "The download didn’t match the plugin list. Try again later.",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "Cause shown under a plugin that could not be installed during first-run setup, when the downloaded file did not match the checksum in the plugin list."
            )
        case .notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotConnectToHost,
             .cannotFindHost, .dataNotAllowed, .internationalRoamingOff:
            return String(
                localized: "Check your connection and try again.",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "Cause shown under a plugin that could not be installed during first-run setup, when the network was unavailable or dropped."
            )
        default:
            return nil
        }
    }
}
