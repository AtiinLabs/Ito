import Foundation
import GRDB
import Testing
@testable import Ito

@MainActor
struct PluginCategoryMappingViewModelTests {
    private struct Fixture {
        let model: PluginCategoryMappingViewModel
        let authority: FakeSyncAuthority
        let services: FakeReviewServices
        let mappings: FakeMappingStore
        let local: FakeLocalCategories
    }

    private func fixture(remote: [PluginRemoteCategory], local names: [String] = ["Reading", "Favorites"]) -> Fixture {
        let authority = FakeSyncAuthority()
        let services = FakeReviewServices()
        services.remote = remote
        let mappings = FakeMappingStore()
        let local = FakeLocalCategories(names: names)
        let model = PluginCategoryMappingViewModel(pluginID: syncTestPluginID, authority: authority, services: services,
                                                   mappings: mappings, localCategories: local)
        return Fixture(model: model, authority: authority, services: services, mappings: mappings, local: local)
    }

    @Test func loadingSuggestsAnExactNameMatchButMapsAndCreatesNothing() async {
        let f = fixture(remote: [PluginRemoteCategory(id: "1", name: "reading"), PluginRemoteCategory(id: "2", name: "Webtoons")])

        await f.model.load()

        #expect(f.model.rows.map(\.state) == [
            .unmapped(suggestion: PluginLocalCategoryChoice(id: "ito-0", name: "Reading")),
            .unmapped(suggestion: nil)
        ])
        #expect(f.mappings.bound.isEmpty)
        #expect(f.local.created.isEmpty)
    }

    @Test func aServerCategoryWithTheOpaqueIdZeroMapsLikeAnyOther() async {
        let f = fixture(remote: [PluginRemoteCategory(id: "0", name: "Inbox")])
        await f.model.load()

        await f.model.choose(PluginLocalCategoryChoice(id: "ito-1", name: "Favorites"), for: "0")

        #expect(f.mappings.bound.map(\.remoteCategoryId) == ["0"])
        #expect(f.model.rows.first?.state == .mapped(PluginLocalCategoryChoice(id: "ito-1", name: "Favorites")))
        #expect(f.model.phase == .ready)
    }

    @Test func mappingsAreBoundToTheLoadedServerScope() async {
        let f = fixture(remote: [PluginRemoteCategory(id: "7", name: "Reading")])
        await f.model.load()

        await f.model.choose(PluginLocalCategoryChoice(id: "ito-0", name: "Reading"), for: "7")

        #expect(f.mappings.bound.first?.serverScopeId == "scope-1")
        #expect(f.mappings.bound.first?.remoteName == "Reading")
    }

    @Test func createAndMapCreatesTheItoCategoryOnlyWhenAskedAndMapsToIt() async {
        let f = fixture(remote: [PluginRemoteCategory(id: "3", name: "Webtoons")])
        await f.model.load()

        await f.model.createAndMap(remoteID: "3")

        #expect(f.local.created == ["Webtoons"])
        #expect(f.mappings.bound.first?.itoCategoryId == "ito-new-1")
    }

    @Test func dontSyncClearsTheBoundMapping() async {
        let f = fixture(remote: [PluginRemoteCategory(id: "1", name: "Reading")])
        await f.model.load()
        await f.model.choose(PluginLocalCategoryChoice(id: "ito-0", name: "Reading"), for: "1")

        await f.model.dontSync(remoteID: "1")

        #expect(f.mappings.bound.isEmpty)
        #expect(f.model.rows.first?.state == .unmapped(suggestion: PluginLocalCategoryChoice(id: "ito-0", name: "Reading")))
    }

    @Test func aRestoredMappingStaysInertUntilConfirmedAgainstTheServersCurrentCategory() async {
        let f = fixture(remote: [PluginRemoteCategory(id: "1", name: "Reading (renamed)")])
        f.mappings.seedRestored(remoteID: "1", name: "Reading", itoID: "ito-0")
        await f.model.load()

        #expect(f.model.rows.first?.state == .restored(PluginLocalCategoryChoice(id: "ito-0", name: "Reading"), onServer: true))
        #expect(f.mappings.bound.isEmpty)

        await f.model.confirmRestored(remoteID: "1")

        #expect(f.mappings.bound.first?.remoteName == "Reading (renamed)")
        #expect(f.mappings.bound.first?.itoCategoryId == "ito-0")
        #expect(f.model.rows.first?.state == .mapped(PluginLocalCategoryChoice(id: "ito-0", name: "Reading")))
    }

    @Test func aRestoredMappingTheServerNoLongerListsCannotBeConfirmedOnlyDiscarded() async {
        let f = fixture(remote: [PluginRemoteCategory(id: "1", name: "Reading")])
        f.mappings.seedRestored(remoteID: "gone", name: "Old", itoID: "ito-1")
        await f.model.load()

        #expect(f.model.rows.last?.id == "gone")
        #expect(f.model.rows.last?.state == .restored(PluginLocalCategoryChoice(id: "ito-1", name: "Favorites"), onServer: false))

        await f.model.confirmRestored(remoteID: "gone")
        #expect(f.mappings.bound.isEmpty)

        await f.model.dontSync(remoteID: "gone")
        #expect(f.mappings.restored.isEmpty)
        #expect(f.model.rows.map(\.id) == ["1"])
    }

    @Test func choosingForARestoredRowReplacesTheRestoredMapping() async {
        let f = fixture(remote: [PluginRemoteCategory(id: "1", name: "Reading")])
        f.mappings.seedRestored(remoteID: "1", name: "Reading", itoID: "ito-0")
        await f.model.load()

        await f.model.choose(PluginLocalCategoryChoice(id: "ito-1", name: "Favorites"), for: "1")

        #expect(f.mappings.restored.isEmpty)
        #expect(f.mappings.bound.first?.itoCategoryId == "ito-1")
    }

    @Test func aWriteUnderAStaleBindingStoresNothingAndReloadsTheNewServer() async {
        let f = fixture(remote: [PluginRemoteCategory(id: "1", name: "Reading")])
        await f.model.load()

        f.authority.rotate(revision: "rev-2")
        await f.model.choose(PluginLocalCategoryChoice(id: "ito-0", name: "Reading"), for: "1")

        #expect(f.mappings.bound.isEmpty)
        #expect(f.model.phase == .failed(.updateFailed))
    }

    @Test func anUnreadableServerCategoryListIsAnErrorNeverAnEmptyList() async {
        let f = fixture(remote: [PluginRemoteCategory(id: "1", name: "Reading")])
        await f.model.load()

        f.services.remoteError = SyncTestFailure()
        await f.model.load()

        #expect(f.model.phase == .failed(.loadFailed))
        #expect(f.model.rows.isEmpty)
    }

    @Test func aFailedWriteIsReportedAndRowsReflectWhatWasStored() async {
        let f = fixture(remote: [PluginRemoteCategory(id: "1", name: "Reading")])
        await f.model.load()
        f.mappings.writeError = SyncTestFailure()

        await f.model.choose(PluginLocalCategoryChoice(id: "ito-0", name: "Reading"), for: "1")

        #expect(f.model.phase == .failed(.updateFailed))
        #expect(f.model.rows.first?.state == .unmapped(suggestion: PluginLocalCategoryChoice(id: "ito-0", name: "Reading")))
    }

    @Test func systemCategoriesAreNeverOffered() async {
        let f = fixture(remote: [PluginRemoteCategory(id: "1", name: "Uncategorized")], local: [])
        f.local.categories = [LibraryCategory(id: "sys", name: "Uncategorized", sortOrder: 0, isSystemCategory: true)]

        await f.model.load()

        #expect(f.model.choices.isEmpty)
        #expect(f.model.rows.first?.state == .unmapped(suggestion: nil))
    }

    @Test func aChoiceThatCannotDiscardTheRestoredMappingStoresNoBoundMapping() async throws {
        let database = try TestDatabase()
        defer { database.cleanup() }
        try await database.dbPool.write { db in
            try db.execute(sql: """
                INSERT INTO libraryCategory (id, name, sortOrder, isSystemCategory, createdAt)
                VALUES ('ito-0', 'Reading', 101, 0, 0), ('ito-1', 'Favorites', 102, 0, 0);
                CREATE TRIGGER refuse_restored_delete BEFORE DELETE ON pluginCategoryMapping
                WHEN OLD.serverScopeId IS NULL
                BEGIN SELECT RAISE(ABORT, 'refused'); END;
                """)
            try PluginCategoryMappingStore.restoreMapping(
                pluginId: syncTestPluginID, remoteCategoryId: "1", remoteName: "Reading", itoCategoryId: "ito-0", in: db
            )
        }
        let store = PluginCategoryMappingStore(dbPool: database.dbPool)
        let authority = FakeSyncAuthority()
        let services = FakeReviewServices()
        services.remote = [PluginRemoteCategory(id: "1", name: "Reading")]
        let model = PluginCategoryMappingViewModel(pluginID: syncTestPluginID, authority: authority, services: services,
                                                   mappings: store, localCategories: FakeLocalCategories(names: ["Reading", "Favorites"]))
        await model.load()

        await model.choose(PluginLocalCategoryChoice(id: "ito-1", name: "Favorites"), for: "1")

        #expect(model.phase == .failed(.updateFailed))
        let scope = authority.binding.scope.serverScopeId
        #expect(try await store.boundMappings(pluginId: syncTestPluginID, serverScopeId: scope).isEmpty)
        #expect(try await store.restoredMappings(pluginId: syncTestPluginID).map(\.itoCategoryId) == ["ito-0"])
    }
}
