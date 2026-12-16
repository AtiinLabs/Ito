import Foundation

/// A candidate that has been fetched, unpacked and decoded to text, ready for ranking and loading.
nonisolated struct FoundSubtitle: Hashable, Sendable {
    let candidate: SubtitleCandidate
    /// The decoded subtitle text (UTF-8 after normalization). Never logged.
    let text: String
    /// The member file name inside an archive, if any. Display only; never used as a path.
    let memberName: String?
}
