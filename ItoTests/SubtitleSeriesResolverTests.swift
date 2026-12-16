import Foundation
import Testing
import ito_runner
@testable import Ito

@Suite(.serialized)
struct SubtitleSeriesResolverTests {
    private static let media = MediaIdentity(pluginId: "plugin.anime", canonicalMediaId: "show-1", mediaKind: .anime)

    private static func identity(_ aniListID: Int, malID: Int? = nil) -> SeriesIdentity {
        SeriesIdentity(aniListID: aniListID, malID: malID, format: nil, episodeCount: nil, titles: [], seasonYear: nil)
    }

    @Test func savedChoiceWinsWithoutConsultingAnyLaterStep() async throws {
        let resolver = Self.resolver(
            savedChoice: { _ in "555" },
            trackerAniList: { _ in throw StubFailure.unexpectedCall },
            trackerMAL: { _ in throw StubFailure.unexpectedCall },
            malToAniList: { _ in throw StubFailure.unexpectedCall },
            bangumiMAL: { _ in throw StubFailure.unexpectedCall },
            titleMatch: { _ in throw StubFailure.unexpectedCall }
        )

        let result = try await resolver.resolve(Self.media, title: "Show", titleMatchingEnabled: true)

        #expect(result == .resolved(Self.identity(555), evidence: .userChoice))
    }

    @Test func trackerAniListLinkBeatsAMALLinkEvenWhenBothExist() async throws {
        let resolver = Self.resolver(
            trackerAniList: { _ in 1 },
            trackerMAL: { _ in 2 },
            malToAniList: { _ in 99 }
        )

        let result = try await resolver.resolve(Self.media, title: "Show", titleMatchingEnabled: false)

        #expect(result == .resolved(Self.identity(1), evidence: .trackerLink))
    }

    @Test func trackerMALLinkIsResolvedToAniListThroughTheExactLookup() async throws {
        let resolver = Self.resolver(
            trackerMAL: { _ in 20 },
            malToAniList: { malID in malID == 20 ? 200 : nil }
        )

        let result = try await resolver.resolve(Self.media, title: "Show", titleMatchingEnabled: false)

        #expect(result == .resolved(Self.identity(200, malID: 20), evidence: .malIDLookup))
    }

    @Test func bangumiUniqueLinkIsUsedWhenTheMALLinkHasNoAniListMatch() async throws {
        let resolver = Self.resolver(
            trackerMAL: { _ in 20 },
            malToAniList: { malID in malID == 30 ? 300 : nil },
            bangumiMAL: { _ in .unique(30) }
        )

        let result = try await resolver.resolve(Self.media, title: "Show", titleMatchingEnabled: false)

        #expect(result == .resolved(Self.identity(300, malID: 30), evidence: .bangumiUnique))
    }

    @Test func conflictingBangumiLinksAreAmbiguousAndNeverFallThroughToTitles() async throws {
        let resolver = Self.resolver(
            bangumiMAL: { _ in .ambiguous },
            titleMatch: { _ in throw StubFailure.unexpectedCall }
        )

        let result = try await resolver.resolve(Self.media, title: "Show", titleMatchingEnabled: true)

        #expect(result == .ambiguous)
    }

    @Test func lookupFailureIsAnErrorAndNeverReportedAsUnresolved() async throws {
        let resolver = Self.resolver(
            trackerMAL: { _ in 20 },
            malToAniList: { _ in throw StubFailure.transport }
        )

        await #expect(throws: StubFailure.transport) {
            try await resolver.resolve(Self.media, title: "Show", titleMatchingEnabled: false)
        }
    }

    @Test func bangumiLookupFailureIsAnErrorAndNeverReportedAsUnresolved() async throws {
        let resolver = Self.resolver(
            bangumiMAL: { _ in throw StubFailure.transport }
        )

        await #expect(throws: StubFailure.transport) {
            try await resolver.resolve(Self.media, title: "Show", titleMatchingEnabled: false)
        }
    }

    @Test func titleLookupFailureIsAnErrorAndNeverReportedAsUnresolved() async throws {
        let resolver = Self.resolver(
            titleMatch: { _ in throw StubFailure.transport }
        )

        await #expect(throws: StubFailure.transport) {
            try await resolver.resolve(Self.media, title: "Show", titleMatchingEnabled: true)
        }
    }

    @Test func aniListHavingNoMatchForTheMALLinkIsUnresolvedNotAnError() async throws {
        let resolver = Self.resolver(
            trackerMAL: { _ in 20 },
            malToAniList: { _ in nil }
        )

        let result = try await resolver.resolve(Self.media, title: "Show", titleMatchingEnabled: false)

        #expect(result == .unresolved)
    }

    @Test func titleMatchingIsOffByDefaultSoTitlesAreNeverGuessed() async throws {
        let resolver = Self.resolver(
            titleMatch: { _ in .unique(7) }
        )

        let result = try await resolver.resolve(Self.media, title: "Show", titleMatchingEnabled: false)

        #expect(result == .unresolved)
    }

    @Test func uniqueExactTitleMatchResolvesOnlyWhenTitleMatchingIsOptedIn() async throws {
        let resolver = Self.resolver(
            titleMatch: { _ in .unique(7) }
        )

        let result = try await resolver.resolve(Self.media, title: "Show", titleMatchingEnabled: true)

        #expect(result == .resolved(Self.identity(7), evidence: .titleMatch))
    }

    @Test func ambiguousTitleMatchAsksTheUserInsteadOfPickingOne() async throws {
        let resolver = Self.resolver(
            titleMatch: { _ in .ambiguous }
        )

        let result = try await resolver.resolve(Self.media, title: "Show", titleMatchingEnabled: true)

        #expect(result == .ambiguous)
    }

    @Test func noSignalFromAnyStepIsUnresolved() async throws {
        let resolver = Self.resolver()

        let result = try await resolver.resolve(Self.media, title: "Show", titleMatchingEnabled: true)

        #expect(result == .unresolved)
    }

    private enum StubFailure: Error, Equatable {
        case transport
        case unexpectedCall
    }

    private static func resolver(
        savedChoice: @escaping SubtitleSeriesResolver.SavedChoiceLoader = { _ in nil },
        trackerAniList: @escaping SubtitleSeriesResolver.TrackerAniListLoader = { _ in nil },
        trackerMAL: @escaping SubtitleSeriesResolver.TrackerMALLoader = { _ in nil },
        malToAniList: @escaping SubtitleSeriesResolver.MALToAniListLoader = { _ in nil },
        bangumiMAL: @escaping SubtitleSeriesResolver.BangumiMALLoader = { _ in SubtitleSeriesLookupOutcome<Int>.none },
        titleMatch: @escaping SubtitleSeriesResolver.TitleMatchLoader = { _ in SubtitleSeriesLookupOutcome<Int>.none }
    ) -> SubtitleSeriesResolver {
        SubtitleSeriesResolver(
            savedChoice: savedChoice,
            trackerAniList: trackerAniList,
            trackerMAL: trackerMAL,
            malToAniList: malToAniList,
            bangumiMAL: bangumiMAL,
            titleMatch: titleMatch
        )
    }
}
