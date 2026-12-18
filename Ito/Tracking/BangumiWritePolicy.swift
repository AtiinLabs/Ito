import Foundation
import BangumiSDK

nonisolated enum BangumiTrackerError: Error, Equatable, Sendable, LocalizedError, TrackerUserFacingError {
    case invalidMediaID
    case invalidRemoteEntry
    case unsupportedRemoteStatus(Int)
    case invalidStatus(String)
    case collectionUnavailable
    case incompleteEpisodes
    case invalidEpisodeOrder
    case targetOutOfRange
    case partialUpdate
    case updateOutcomeUnknown
    case tokenRejected
    case tokenAuthenticationRequired
    case unconfirmedProgress

    var errorDescription: String? { userMessage }

    var userMessage: String {
        switch self {
        case .invalidMediaID:
            String(localized: "The linked Bangumi id is invalid.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .invalidRemoteEntry:
            String(localized: "Bangumi returned an incomplete or mismatched entry. Check that this entry is accessible in Bangumi.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .unsupportedRemoteStatus(let state):
            String(
                localized: "Bangumi reports library state \(state), which Ito does not support yet.",
                bundle: AppLocalization.bundle,
                locale: AppLocalization.locale,
                comment: "The interpolated number is the tracker’s unknown collection status code."
            )
        case .invalidStatus:
            String(localized: "Bangumi does not support the selected library status.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .collectionUnavailable:
            String(localized: "This entry is unavailable or private on Bangumi. Make sure it is accessible to your account.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .incompleteEpisodes:
            String(localized: "Bangumi returned an incomplete episode list. Try again before saving progress.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .invalidEpisodeOrder:
            String(localized: "Bangumi's episode ordering is ambiguous. Ito could not safely update progress.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .targetOutOfRange:
            String(localized: "The requested progress is outside Bangumi's supported range.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .partialUpdate:
            String(localized: "Bangumi accepted part of this update. Review the entry in Bangumi before trying again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .updateOutcomeUnknown:
            String(localized: "Ito could not confirm whether Bangumi saved this update. Check the entry before trying again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .tokenRejected:
            String(localized: "Bangumi rejected this personal access token. Create a new token with the needed permissions and sign in again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .tokenAuthenticationRequired:
            String(localized: "Sign in to Bangumi with a personal access token.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        case .unconfirmedProgress:
            String(localized: "Bangumi did not confirm this progress. Review the entry on Bangumi before trying again.", bundle: AppLocalization.bundle, locale: AppLocalization.locale)
        }
    }
}

nonisolated struct BangumiEntrySnapshot: Equatable, Sendable {
    enum State: Equatable, Sendable {
        case wish
        case done
        case doing
        case onHold
        case dropped
        case unknown(Int)

        init(_ state: BangumiCollectionState) {
            switch state {
            case .wish: self = .wish
            case .done: self = .done
            case .doing: self = .doing
            case .onHold: self = .onHold
            case .dropped: self = .dropped
            default: self = .unknown(state.rawValue)
            }
        }

        var remoteValue: BangumiCollectionState? {
            switch self {
            case .wish: .wish
            case .done: .done
            case .doing: .doing
            case .onHold: .onHold
            case .dropped: .dropped
            case .unknown: nil
            }
        }

        var trackerStatus: String? {
            switch self {
            case .wish: "PLANNING"
            case .done: "COMPLETED"
            case .doing: "CURRENT"
            case .onHold: "PAUSED"
            case .dropped: "DROPPED"
            case .unknown: nil
            }
        }
    }

    let state: State
    let progress: Int
    let total: Int?
}

nonisolated struct BangumiEntryPatch: Equatable, Sendable {
    var state: BangumiCollectionState?
    var progress: Int?
}

nonisolated enum BangumiWritePolicy {
    static func patch(
        for snapshot: BangumiEntrySnapshot, progress: Int?, status: String?, isManual: Bool = false
    ) throws -> BangumiEntryPatch? {
        _ = try trackerStatus(for: snapshot)
        if isManual || status != nil {
            return try explicitPatch(for: snapshot, progress: progress, status: status)
        }
        return automaticPatch(for: snapshot, progress: progress)
    }

    static func trackerStatus(for snapshot: BangumiEntrySnapshot) throws -> String {
        guard let status = snapshot.state.trackerStatus else {
            if case .unknown(let raw) = snapshot.state { throw BangumiTrackerError.unsupportedRemoteStatus(raw) }
            throw BangumiTrackerError.invalidRemoteEntry
        }
        return status
    }

    private static func automaticPatch(for snapshot: BangumiEntrySnapshot, progress: Int?) -> BangumiEntryPatch? {
        guard let progress, progress > 0 else { return nil }
        let target = capped(progress, total: snapshot.total)
        switch snapshot.state {
        case .doing where target > snapshot.progress:
            return BangumiEntryPatch(progress: target)
        case .wish where snapshot.progress == 0 && progress == 1:
            return BangumiEntryPatch(state: .doing, progress: 1)
        default:
            return nil
        }
    }

    private static func explicitPatch(
        for snapshot: BangumiEntrySnapshot, progress: Int?, status: String?
    ) throws -> BangumiEntryPatch? {
        let newState: BangumiCollectionState?
        switch status {
        case "CURRENT": newState = .doing
        case "PLANNING": newState = .wish
        case "COMPLETED": newState = .done
        case "PAUSED": newState = .onHold
        case "DROPPED": newState = .dropped
        case nil: newState = nil
        case let status?: throw BangumiTrackerError.invalidStatus(status)
        }
        var patch = BangumiEntryPatch()
        if snapshot.state.remoteValue != newState { patch.state = newState }
        if let progress {
            guard progress >= 0, snapshot.total.map({ progress <= $0 }) ?? true else {
                throw BangumiTrackerError.targetOutOfRange
            }
            guard progress >= snapshot.progress else { throw BangumiTrackerError.unconfirmedProgress }
            if progress > snapshot.progress { patch.progress = progress }
        }
        return patch == BangumiEntryPatch() ? nil : patch
    }

    /// `ep` is subject-local; Bangumi's displayed `sort` may continue a preceding season.
    /// The endpoint binds the subject; its episode objects need not repeat the subject ID.
    static func episodesToMark(
        _ collections: [BangumiEpisodeCollection], subjectID: Int, target: Int
    ) throws -> [Int] {
        var seenIDs = Set<Int>()
        var mainEpisodeNumbers = Set<Int>()
        var lastMainNumber = 0
        var updates: [Int] = []
        for item in collections {
            let episode = item.episode
            guard episode.id > 0, episode.subjectID.map({ $0 == subjectID }) ?? true,
                  seenIDs.insert(episode.id).inserted else { throw BangumiTrackerError.invalidEpisodeOrder }
            guard item.type == .unread || item.type == .wish || item.type == .watched || item.type == .dropped else {
                throw BangumiTrackerError.invalidRemoteEntry
            }
            guard episode.type == 0 else { continue }
            guard let number = episode.episodeNumber.flatMap(Int.init(exactly:)), number > 0,
                  mainEpisodeNumbers.insert(number).inserted else { throw BangumiTrackerError.invalidEpisodeOrder }
            lastMainNumber = max(lastMainNumber, number)
            if number <= target, item.type != .watched, item.type != .dropped {
                updates.append(episode.id)
            }
        }
        guard mainEpisodeNumbers.count == lastMainNumber else { throw BangumiTrackerError.invalidEpisodeOrder }
        guard target > 0, target <= lastMainNumber else { throw BangumiTrackerError.targetOutOfRange }
        return updates
    }

    private static func capped(_ progress: Int, total: Int?) -> Int {
        guard let total, total > 0 else { return progress }
        return min(progress, total)
    }

}
