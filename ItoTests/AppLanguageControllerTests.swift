import Foundation
import Testing
@testable import Ito

/// Controller tests inject the language sink; none mutates process-wide lookup state.
@Suite(.serialized)
@MainActor
struct AppLanguageGlobalStateTests {
    @MainActor
    struct ControllerTests {
        private func makeController(
            explicit: [String]? = nil,
            device: [String] = ["en-US"],
            progress: TranslationProgress? = TranslationProgress(
                sourceLanguage: "en", total: 1772, translated: ["zh-Hans": 936, "id": 3]
            )
        ) -> (controller: AppLanguageController, store: InMemoryAppLanguageSelectionStore, applied: AppliedLanguage) {
            let store = InMemoryAppLanguageSelectionStore(explicitLanguages: explicit, deviceLanguages: device)
            let applied = AppliedLanguage()
            return (
                AppLanguageController(store: store, progress: StaticTranslationProgressSource(progress: progress),
                                      localizations: ["Base", "zh-Hans", "en", "id", "en"],
                                      applyLanguage: { applied.code = $0 }),
                store,
                applied
            )
        }

        @Test func thePersistedChoiceInitializesTheLookupSnapshotBeforeTheFirstRender() {
            let (controller, _, applied) = makeController(explicit: ["zh-Hans"])
            #expect(controller.selection == .language("zh-Hans"))
            #expect(applied.code == "zh-Hans")
            #expect(controller.locale.languageCode == "zh")
            #expect(controller.locale.scriptCode == "Hans")
            #expect(controller.locale.regionCode == Locale.current.regionCode)
        }

        @Test func anUnknownPersistedChoiceUsesTheNativeDeviceList() {
            let (controller, _, applied) = makeController(explicit: ["fr-FR"], device: ["id-ID"])
            #expect(controller.selection == .automatic)
            #expect(controller.effectiveLanguage.code == "id")
            #expect(applied.code == "id")
        }

        @Test func everyBundledLanguageIsListedOnceSortedByEndonymWithItsShare() {
            let rows = makeController().controller.rows
            #expect(Set(rows.map(\.id)) == ["en", "id", "zh-Hans"])
            #expect(rows.count == 3)
            #expect(rows.map(\.language.endonym) == rows.map(\.language.endonym).sorted {
                $0.localizedStandardCompare($1) == .orderedAscending
            })
            #expect(rows.first(where: { $0.id == "en" })?.share?.isComplete == true)
            #expect(rows.first(where: { $0.id == "zh-Hans" })?.share == TranslationShare(translated: 936, total: 1772))
            #expect(rows.first(where: { $0.id == "id" })?.share?.isUnderOnePercent == true)
        }

        @Test func withoutProgressLanguagesRemainAvailable() {
            let rows = makeController(progress: nil).controller.rows
            #expect(Set(rows.map(\.id)) == ["en", "id", "zh-Hans"])
            #expect(rows.allSatisfy { $0.share == nil })
        }

        @Test func aChoicePersistsAndAutomaticRemovesItWithoutChangingTheNativeLanguage() {
            let nativeBefore = Locale.preferredLanguages
            let (controller, store, applied) = makeController(device: ["id-ID", "en-US"])
            controller.select(.language("zh-Hans"))
            #expect(store.explicitLanguages == ["zh-Hans"])
            #expect(controller.locale.languageCode == "zh")
            #expect(controller.locale.regionCode == Locale.current.regionCode)
            #expect(applied.code == "zh-Hans")
            controller.select(.automatic)
            #expect(store.explicitLanguages == nil)
            #expect(controller.effectiveLanguage.code == "id")
            #expect(applied.code == "id")
            #expect(Locale.preferredLanguages == nativeBefore)
        }

        @Test func refreshesAreIdempotentAndDeferredUntilLeavingWhenRequested() {
            let (controller, _, _) = makeController()
            controller.select(.automatic)
            #expect(controller.contentRevision == 0)
            controller.select(.language("zh-Hans"), refresh: .whenLeaving)
            controller.select(.language("zh-Hans"), refresh: .whenLeaving)
            #expect(controller.contentRevision == 0)
            #expect(controller.selection == .language("zh-Hans"))
            controller.flushPendingRefresh()
            controller.flushPendingRefresh()
            #expect(controller.contentRevision == 1)
            controller.select(.language("id"), refresh: .whenLeaving)
            controller.select(.automatic, refresh: .immediately)
            controller.flushPendingRefresh()
            #expect(controller.contentRevision == 2)
        }

        @Test func anUnbundledLanguageIsIgnored() {
            let (controller, store, _) = makeController()
            controller.select(.language("xx"))
            #expect(controller.selection == .automatic)
            #expect(store.explicitLanguages == nil)
            #expect(controller.contentRevision == 0)
        }

        @Test func theAppOwnedPreferenceDoesNotWriteTheSystemLanguageKey() throws {
            let suite = "AppLanguageControllerTests-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(["en-US"], forKey: "AppleLanguages")
            let store = UserDefaultsAppLanguageSelectionStore(defaults: defaults)
            store.setExplicitLanguages(["zh-Hans"])
            #expect(store.explicitLanguages == ["zh-Hans"])
            #expect(defaults.stringArray(forKey: "AppleLanguages") == ["en-US"])
            store.setExplicitLanguages(nil)
            #expect(store.explicitLanguages == nil)
            #expect(defaults.stringArray(forKey: "AppleLanguages") == ["en-US"])
        }

        @Test func theFixtureStoreNeverWritesStandardDefaults() {
            let before = UserDefaults.standard.stringArray(forKey: UserDefaultsAppLanguageSelectionStore.key)
            let (controller, _, _) = makeController()
            controller.select(.language("zh-Hans"))
            #expect(UserDefaults.standard.stringArray(forKey: UserDefaultsAppLanguageSelectionStore.key) == before)
        }

        @Test func unsupportedPreferencesFallBackToEnglishEvenWithChineseListedFirst() {
            let (controller, _, applied) = makeController(device: ["fr-FR", "de-DE"])
            #expect(controller.resolvedAutomaticLanguage.code == "en")
            #expect(applied.code == "en")
        }

        private final class AppliedLanguage {
            var code: String?
        }
    }
}
