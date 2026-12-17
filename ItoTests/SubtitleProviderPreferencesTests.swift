import XCTest
@testable import Ito

final class SubtitleProviderPreferencesTests: XCTestCase {
    func testEmptyGarbageAndNonObjectJSONDisableNothing() {
        XCTAssertEqual(SubtitleFinderPreferences.disabledProviders(fromJSON: ""), [])
        XCTAssertEqual(SubtitleFinderPreferences.disabledProviders(fromJSON: "not json"), [])
        XCTAssertEqual(SubtitleFinderPreferences.disabledProviders(fromJSON: "[\"jimaku\"]"), [])
        XCTAssertEqual(SubtitleFinderPreferences.disabledProviders(fromJSON: "\"jimaku\""), [])
        XCTAssertEqual(SubtitleFinderPreferences.disabledProviders(fromJSON: "null"), [])
    }

    func testOnlyFalseEntriesAreDisabled() {
        let disabled = SubtitleFinderPreferences.disabledProviders(fromJSON: "{\"jimaku\":false,\"subdl\":true}")

        XCTAssertEqual(disabled, [.jimaku])
    }

    func testUnknownKeysAreIgnored() {
        let disabled = SubtitleFinderPreferences.disabledProviders(
            fromJSON: "{\"not-a-provider\":false,\"subdl\":false}"
        )

        XCTAssertEqual(disabled, [.subdl])
    }

    func testMissingProvidersStayEnabled() {
        let disabled = SubtitleFinderPreferences.disabledProviders(fromJSON: "{\"jimaku\":false}")
        let preferences = SubtitleFinderPreferences(disabledProviders: disabled)

        XCTAssertFalse(preferences.isEnabled(.jimaku))
        XCTAssertTrue(preferences.isEnabled(.subdl))
    }

    func testEncodedJSONRoundTripsDisabledProviders() {
        let json = SubtitleFinderPreferences.providerEnabledJSON(disabled: [.subdl])

        XCTAssertEqual(SubtitleFinderPreferences.disabledProviders(fromJSON: json), [.subdl])
    }

    func testEncodedJSONContainsEveryProviderKey() throws {
        let json = SubtitleFinderPreferences.providerEnabledJSON(disabled: [.subdl])
        let map = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Bool]
        )

        XCTAssertEqual(Set(map.keys), Set(SubtitleProviderID.allCases.map(\.rawValue)))
        XCTAssertEqual(map["subdl"], false)
        XCTAssertEqual(map["jimaku"], true)
    }

    func testEncodedJSONIsStableForSameInput() {
        let first = SubtitleFinderPreferences.providerEnabledJSON(disabled: [.subdl, .jimaku])
        let second = SubtitleFinderPreferences.providerEnabledJSON(disabled: [.jimaku, .subdl])

        XCTAssertEqual(first, second)
    }
}
