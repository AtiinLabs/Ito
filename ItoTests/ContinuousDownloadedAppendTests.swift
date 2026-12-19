import Foundation
import Testing
import ito_runner
@testable import Ito

/// A source that is unreachable: every request fails the way a dead zone fails it.
@MainActor
private final class DeadZoneRemote: MangaPageLoading {
    private(set) var calls: [String] = []

    func pages(for entry: MediaEntry, chapter: Chapter, operation: PluginNetworkOperation) async throws -> [Page] {
        calls.append(chapter.key)
        throw URLError(.notConnectedToInternet)
    }
}

/// A continuous reader of chapters 1...3 whose copies are all verified, read through the production preparer
/// over a real store, with a source that never answers.
@MainActor
private struct DownloadedSeries {
    let fixture: OfflineStoreFixture
    let store: OfflineChapterStore
    let availability: ReaderAvailabilityFake
    let remote: DeadZoneRemote
    let viewModel: MangaReaderViewModel

    static func open(isOffline: Bool) async throws -> DownloadedSeries {
        let c1 = readerChapter("c1", 1), c2 = readerChapter("c2", 2), c3 = readerChapter("c3", 3)
        let fixture = try OfflineStoreFixture()
        let store = fixture.makeStore()
        for key in ["c1", "c2", "c3"] {
            _ = try await fixture.publishedEdition(store, chapterKey: key, canonicalMediaId: "m")
        }
        let manga = Manga(key: "m", title: "M", viewer: .Webtoon, chapters: [c3, c2, c1])
        let availability = ReaderAvailabilityFake(isOffline: isOffline, verified: ["c1", "c2", "c3"])
        let base = makeMangaReaderSubject(manga: manga, initialChapter: c1, offlineAvailability: availability)
        let remote = DeadZoneRemote()
        let viewModel = MangaReaderViewModel(
            chapterPreparer: MediaDetailReaderChapterPreparer(
                pluginID: "plugin.test",
                content: ReaderContentSource(remote: ItoRunner()),
                local: store,
                remoteManga: remote,
                remoteNovel: nil
            ),
            routeSession: base.session,
            routeVisitID: UUID(),
            presentationMode: .live,
            pluginID: "plugin.test",
            entry: .manga(manga),
            initialChapter: c1,
            dependencies: base.dependencies,
            offline: ReaderOfflineContext(availability: availability)
        )
        viewModel.appear()
        viewModel.start()
        await viewModel.waitForTestingOperations()
        return DownloadedSeries(
            fixture: fixture, store: store, availability: availability, remote: remote, viewModel: viewModel
        )
    }

    var loaded: [String] { viewModel.segments.map(\.chapter.key) }

    /// Whether every downloaded page the reader holds for `key` still resolves through the lease table, which
    /// is what the image pipeline needs to show it.
    func pagesAreLeased(of key: String) -> Bool {
        guard let segment = viewModel.segments.first(where: { $0.chapter.key == key }) else { return false }
        return segment.pages.allSatisfy { page in
            guard case .url(let value) = page.content, let url = URL(string: value),
                  let parsed = try? OfflineAssetLocator.parse(url) else { return false }
            return store.leases.resolvePage(token: parsed.token, fileName: parsed.fileName) != nil
        }
    }
}

@MainActor
struct ContinuousDownloadedAppendTests {
    /// The network flapping and the source dead change nothing about a chapter that is downloaded: it appends
    /// from its copy and the source is never asked.
    @available(iOS 16, *)
    @Test(.timeLimit(.minutes(1)))
    func aDownloadedChapterAppendsWhileTheNetworkFlapsAndTheSourceIsDead() async throws {
        let series = try await DownloadedSeries.open(isOffline: false)

        series.viewModel.appendNextChapter()
        series.availability.isOffline = true
        series.availability.isOffline = false
        series.availability.isOffline = true
        await series.viewModel.waitForTestingOperations()
        series.viewModel.appendNextChapter()
        series.availability.isOffline = false
        await series.viewModel.waitForTestingOperations()

        #expect(series.loaded == ["c1", "c2", "c3"])
        #expect(!series.viewModel.appendFailed)
        #expect(series.remote.calls.isEmpty)
    }

    /// The reader holds what pins an appended downloaded chapter's copy for as long as the chapter is loaded.
    /// Without it the copy's lease is released at once, and every page of the chapter fails to load.
    @available(iOS 16, *)
    @Test(.timeLimit(.minutes(1)))
    func anAppendedDownloadedChapterKeepsItsCopyLeased() async throws {
        let series = try await DownloadedSeries.open(isOffline: true)
        #expect(series.pagesAreLeased(of: "c1"))

        series.viewModel.appendNextChapter()
        await series.viewModel.waitForTestingOperations()
        #expect(series.loaded == ["c1", "c2"])
        #expect(
            series.viewModel.chapterResolvers[ExactChapterKey("c2")] != nil,
            "the resolver that pins c2's lease is dropped as it is retained, before c2 joins the window"
        )
        #expect(series.pagesAreLeased(of: "c2"))

        series.viewModel.appendNextChapter()
        await series.viewModel.waitForTestingOperations()
        #expect(series.loaded == ["c1", "c2", "c3"])
        #expect(series.viewModel.chapterResolvers[ExactChapterKey("c3")] != nil)
        #expect(series.pagesAreLeased(of: "c2"))
        #expect(series.pagesAreLeased(of: "c3"))
    }
}
