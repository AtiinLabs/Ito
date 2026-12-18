import Foundation
import Testing
@testable import Ito

extension AppLanguageGlobalStateTests {
    @MainActor
    struct ExplicitBundleTests {
        @Test func explicitLookupsFollowTheChosenLanguageWithoutMutatingBundleMain() throws {
            _ = try #require(Bundle.main.path(forResource: "zh-Hans", ofType: "lproj"))
            let nativePreferences = Bundle.main.preferredLocalizations
            let nativeString = Bundle.main.localizedString(forKey: "Cancel", value: nil, table: nil)
            let snapshot = AppLocalization.context(for: "zh-Hans")

            #expect(snapshot.bundle.localizedString(forKey: "Cancel", value: nil, table: nil) == "取消")
            let key = "Cancel"
            #expect(String(localized: String.LocalizationValue(key), bundle: snapshot.bundle, locale: snapshot.locale) == "取消")
            #expect(Bundle.main.preferredLocalizations == nativePreferences)
            #expect(Bundle.main.localizedString(forKey: "Cancel", value: nil, table: nil) == nativeString)
        }

        @Test func pluralsUseTheExplicitBundleAndLocale() {
            let snapshot = AppLocalization.context(for: "zh-Hans")
            let name = "Fixture"
            let count = 2
            let result = String(localized: "\(name) has \(count) new episodes.",
                                bundle: snapshot.bundle, locale: snapshot.locale)
            #expect(result == "Fixture 新增 2 集。")
        }

        @Test func standaloneContextsCanBeReadConcurrentlyWithoutChangingTheApplication() async {
            let baseline = AppLocalization.snapshot().code
            await withTaskGroup(of: Bool.self) { group in
                for index in 0..<4 {
                    group.addTask {
                        let code = index.isMultiple(of: 2) ? "zh-Hans" : "en"
                        let context = AppLocalization.context(for: code)
                        for _ in 0..<200 {
                            let value = context.bundle.localizedString(forKey: "Cancel", value: nil, table: nil)
                            if value != (code == "zh-Hans" ? "取消" : "Cancel") { return false }
                        }
                        return true
                    }
                }
                for await valid in group { #expect(valid) }
            }
            #expect(AppLocalization.snapshot().code == baseline)
        }
    }
}
