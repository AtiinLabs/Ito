import XCTest
@testable import Ito

@MainActor
final class LanguageListModelTests: XCTestCase {
    private let english = Locale(identifier: "en_US")
    private let total = 1710

    private func languageRows(
        zhHans: Int? = 918,
        indonesian: Int? = 3
    ) -> [AppLanguageRow] {
        func row(_ code: String, translated: Int?) -> AppLanguageRow {
            AppLanguageRow(
                language: AppLanguage(code: code),
                share: translated.map { TranslationShare(translated: $0, total: total) }
            )
        }
        // The controller sorts by endonym: "Bahasa Indonesia", "English", "简体中文".
        return [
            row("id", translated: indonesian),
            AppLanguageRow(language: AppLanguage(code: "en"), share: TranslationShare(translated: total, total: total)),
            row("zh-Hans", translated: zhHans)
        ]
    }

    private func makeModel(
        rows: [AppLanguageRow]? = nil,
        selection: AppLanguageSelection = .automatic,
        resolved: String = "en"
    ) -> LanguageListModel {
        LanguageListModel(
            rows: rows ?? languageRows(),
            selection: selection,
            resolvedAutomatic: AppLanguage(code: resolved),
            locale: english
        )
    }

    func testAutomaticComesFirstThenEveryLanguageInTheGivenOrder() {
        let model = makeModel()

        XCTAssertEqual(model.rows.map(\.id), [LanguageListModel.automaticRowID, "id", "en", "zh-Hans"])
        XCTAssertEqual(model.rows.map(\.selection), [.automatic, .language("id"), .language("en"), .language("zh-Hans")])
    }

    func testRowsShowEachLanguageUnderItsOwnName() {
        let model = makeModel()

        // Each language is named in itself. The system supplies Indonesian's own name, so compare with it rather than
        // with a spelling one iOS version uses.
        XCTAssertEqual(model.rows.map(\.title).dropFirst(), [AppLanguage(code: "id").endonym, "English", "简体中文"])
        XCTAssertNotEqual(model.rows[1].title, model.rows[1].subtitle, "Indonesian is shown in Indonesian")
        XCTAssertEqual(model.rows[1].subtitle, "Indonesian")
        XCTAssertEqual(model.rows[3].subtitle, "Chinese, Simplified")
    }

    func testSharesReadCompleteUnderOnePercentAndWholePercent() throws {
        let model = makeModel()

        let indonesian = try XCTUnwrap(model.rows[1].share)
        XCTAssertEqual(indonesian.label, .underOnePercent)
        XCTAssertEqual(indonesian.fraction, 3.0 / 1710.0, accuracy: 0.000_001)

        let sourceLanguage = try XCTUnwrap(model.rows[2].share)
        XCTAssertEqual(sourceLanguage.label, .complete)
        XCTAssertEqual(sourceLanguage.fraction, 1)

        let chinese = try XCTUnwrap(model.rows[3].share)
        XCTAssertEqual(chinese.label, .percent(54))
        XCTAssertEqual(chinese.text, "54%")
        XCTAssertEqual(chinese.fraction, 918.0 / 1710.0, accuracy: 0.000_001)
    }

    func testAnAlmostCompleteLanguageNeverReadsAsOneHundredPercent() throws {
        let rows = languageRows(zhHans: total - 1)

        let share = try XCTUnwrap(makeModel(rows: rows).rows[3].share)

        XCTAssertEqual(share.label, .percent(99))
    }

    func testAnUntouchedLanguageReadsZeroPercentNotLessThanOne() throws {
        let rows = languageRows(indonesian: 0)

        let share = try XCTUnwrap(makeModel(rows: rows).rows[1].share)

        XCTAssertEqual(share.label, .percent(0))
        XCTAssertEqual(share.fraction, 0)
    }

    func testPercentagesFollowTheInterfaceLocale() throws {
        let arabic = LanguageListModel(
            rows: languageRows(),
            selection: .automatic,
            resolvedAutomatic: AppLanguage(code: "en"),
            locale: Locale(identifier: "ar_EG")
        )

        let share = try XCTUnwrap(arabic.rows[3].share)

        XCTAssertEqual(share.label, .percent(54))
        XCTAssertNotEqual(share.text, "54%")
    }

    func testChoosingAutomaticSelectsOnlyTheAutomaticRow() {
        let model = makeModel(selection: .automatic)

        XCTAssertEqual(model.rows.filter(\.isSelected).map(\.id), [LanguageListModel.automaticRowID])
    }

    func testChoosingALanguageSelectsOnlyThatRow() {
        let model = makeModel(selection: .language("zh-Hans"))

        XCTAssertEqual(model.rows.filter(\.isSelected).map(\.id), ["zh-Hans"])
    }

    func testChoosingAnUnbundledLanguageSelectsNothing() {
        let model = makeModel(selection: .language("fr"))

        XCTAssertTrue(model.rows.filter(\.isSelected).isEmpty)
    }

    func testAutomaticRowNamesTheLanguageItResolvesTo() throws {
        let resolvedEnglish = makeModel(resolved: "en").rows[0]
        let resolvedChinese = makeModel(resolved: "zh-Hans").rows[0]

        XCTAssertNil(resolvedEnglish.share)
        XCTAssertTrue(try XCTUnwrap(resolvedEnglish.subtitle).contains("English"))
        // The name is the language's own, so a person can recognise it whatever the interface language is.
        XCTAssertTrue(try XCTUnwrap(resolvedChinese.subtitle).contains("简体中文"))
    }

    func testMissingStatisticsKeepEveryLanguageButShowNoShare() {
        let rows = languageRows(zhHans: nil, indonesian: nil).map {
            AppLanguageRow(language: $0.language, share: nil)
        }

        let model = makeModel(rows: rows)

        XCTAssertEqual(model.rows.map(\.id), [LanguageListModel.automaticRowID, "id", "en", "zh-Hans"])
        XCTAssertTrue(model.rows.allSatisfy { $0.share == nil })
    }

    func testSettingsSummaryIsAutomaticOrTheChosenLanguagesOwnName() {
        let automatic = LanguageListModel.summary(selection: .automatic, effective: AppLanguage(code: "zh-Hans"))
        let chosen = LanguageListModel.summary(selection: .language("zh-Hans"), effective: AppLanguage(code: "zh-Hans"))

        XCTAssertFalse(automatic.contains("简体中文"))
        XCTAssertEqual(chosen, "简体中文")
    }
}
