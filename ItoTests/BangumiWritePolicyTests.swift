import Foundation
import BangumiSDK
import Testing
@testable import Ito

struct BangumiWritePolicyTests {
    @Test func automaticProgressOnlyAdvancesCurrentOrStartsAtOne() throws {
        #expect(try BangumiWritePolicy.patch(for: snapshot(.doing, progress: 4), progress: 7, status: nil)
            == BangumiEntryPatch(progress: 7))
        #expect(try BangumiWritePolicy.patch(for: snapshot(.doing, progress: 4, total: 5), progress: 8, status: nil)
            == BangumiEntryPatch(progress: 5))
        #expect(try BangumiWritePolicy.patch(for: snapshot(.wish, progress: 0), progress: 1, status: nil)
            == BangumiEntryPatch(state: .doing, progress: 1))
        #expect(try BangumiWritePolicy.patch(for: snapshot(.wish, progress: 0), progress: 2, status: nil) == nil)
        #expect(try BangumiWritePolicy.patch(for: snapshot(.doing, progress: 4), progress: 3, status: nil) == nil)
    }

    @Test(arguments: [BangumiEntrySnapshot.State.done, .onHold, .dropped])
    func automaticProgressPreservesTerminalAndInactiveStates(_ state: BangumiEntrySnapshot.State) throws {
        #expect(try BangumiWritePolicy.patch(for: snapshot(state, progress: 2), progress: 8, status: nil) == nil)
    }

    @Test func explicitStatusAllowsOnlyDocumentedStatesAndNeverLowersProgress() throws {
        #expect(throws: BangumiTrackerError.unconfirmedProgress) {
            try BangumiWritePolicy.patch(for: snapshot(.done, progress: 8), progress: 2, status: "CURRENT")
        }
        #expect(throws: BangumiTrackerError.targetOutOfRange) {
            try BangumiWritePolicy.patch(for: snapshot(.doing, progress: 2, total: 5), progress: 8, status: "PAUSED")
        }
        #expect(try BangumiWritePolicy.patch(for: snapshot(.done, progress: 8), progress: nil, status: "CURRENT")
            == BangumiEntryPatch(state: .doing))
        #expect(try BangumiWritePolicy.patch(for: snapshot(.doing, progress: 2, total: 5), progress: 3, status: "PAUSED")
            == BangumiEntryPatch(state: .onHold, progress: 3))
        #expect(throws: BangumiTrackerError.invalidStatus("REPEATING")) {
            try BangumiWritePolicy.patch(for: snapshot(.doing, progress: 2), progress: 3, status: "REPEATING")
        }
    }

    @Test func unknownRemoteStatesFailClosed() throws {
        let state = BangumiEntrySnapshot.State.unknown(99)
        #expect(throws: BangumiTrackerError.unsupportedRemoteStatus(99)) {
            try BangumiWritePolicy.trackerStatus(for: snapshot(state, progress: 0))
        }
        #expect(throws: BangumiTrackerError.unsupportedRemoteStatus(99)) {
            try BangumiWritePolicy.patch(for: snapshot(state, progress: 0), progress: 1, status: "CURRENT")
        }
    }

    @Test func animeProgressUsesSubjectLocalEpisodeNumbersAndLeavesSpecialsAlone() throws {
        let episodes = try decodeEpisodes("""
        [
          {"episode":{"id":10,"type":0,"sort":13,"ep":1,"name":"one","name_cn":"","duration":""},"type":0},
          {"episode":{"id":11,"type":0,"sort":14,"ep":2,"name":"two","name_cn":"","duration":""},"type":2},
          {"episode":{"id":12,"type":1,"sort":15,"name":"special","name_cn":"","duration":""},"type":1}
        ]
        """)
        #expect(try BangumiWritePolicy.episodesToMark(episodes, subjectID: 45, target: 2) == [10])
        #expect(throws: BangumiTrackerError.targetOutOfRange) {
            try BangumiWritePolicy.episodesToMark(episodes, subjectID: 45, target: 3)
        }
    }

    @Test func animeProgressRejectsMissingDuplicateOrMismatchedSubjectLocalNumbers() throws {
        let missingNumber = try decodeEpisodes("""
        [{"episode":{"id":10,"type":0,"sort":13,"name":"one","name_cn":"","duration":""},"type":0}]
        """)
        #expect(throws: BangumiTrackerError.invalidEpisodeOrder) {
            try BangumiWritePolicy.episodesToMark(missingNumber, subjectID: 45, target: 1)
        }

        let mismatchedSubject = try decodeEpisodes("""
        [{"episode":{"id":10,"subject_id":99,"type":0,"sort":13,"ep":1,"name":"one","name_cn":"","duration":""},"type":0}]
        """)
        #expect(throws: BangumiTrackerError.invalidEpisodeOrder) {
            try BangumiWritePolicy.episodesToMark(mismatchedSubject, subjectID: 45, target: 1)
        }

        let incomplete = try decodeEpisodes("""
        [{"episode":{"id":10,"type":0,"sort":13,"ep":2,"name":"two","name_cn":"","duration":""},"type":0}]
        """)
        #expect(throws: BangumiTrackerError.invalidEpisodeOrder) {
            try BangumiWritePolicy.episodesToMark(incomplete, subjectID: 45, target: 1)
        }
        #expect(throws: BangumiTrackerError.invalidEpisodeOrder) {
            try BangumiWritePolicy.episodesToMark(mismatchedSubject + mismatchedSubject, subjectID: 99, target: 1)
        }
    }

    @Test func typedBangumiMediaIDsRejectUntypedOrMalformedValues() {
        #expect(BangumiMediaID(rawValue: "anime:42")?.id == 42)
        #expect(BangumiMediaID(rawValue: "book:42")?.rawValue == "book:42")
        #expect(BangumiMediaID(rawValue: "42") == nil)
        #expect(BangumiMediaID(rawValue: "novel:42") == nil)
        #expect(BangumiMediaID(rawValue: "anime:0") == nil)
    }

    private func snapshot(
        _ state: BangumiEntrySnapshot.State,
        progress: Int,
        total: Int? = nil
    ) -> BangumiEntrySnapshot {
        BangumiEntrySnapshot(state: state, progress: progress, total: total)
    }

    private func decodeEpisodes(_ json: String) throws -> [BangumiEpisodeCollection] {
        try JSONDecoder().decode([BangumiEpisodeCollection].self, from: Data(json.utf8))
    }
}
