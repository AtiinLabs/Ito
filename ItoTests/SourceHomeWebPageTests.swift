import Foundation
import XCTest
@testable import Ito

@MainActor
final class SourceHomeWebPageTests: XCTestCase {
    func testWebLinkKeepsItsOriginalDestination() throws {
        let url = try XCTUnwrap(URL(string: "https://example.org/catalog?genre=romance%20comedy&page=2#latest"))
        let page = try XCTUnwrap(SourceHomeWebPage(url))
        XCTAssertEqual(page.url, url)
    }

    func testSourceCannotLaunchNonWebSchemes() throws {
        for raw in [
            "javascript:alert(1)", "file:///private/example", "ito://repo/add",
            "mailto:someone@example.org", "/relative/catalog", "https:/missing-host"
        ] {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertNil(SourceHomeWebPage(url), "A source must not open \(raw) in the in-app browser")
        }
    }

    func testHTTPAndCaseInsensitiveHTTPSAreAccepted() throws {
        for raw in ["http://example.org/", "HTTPS://example.org/catalog"] {
            XCTAssertNotNil(SourceHomeWebPage(try XCTUnwrap(URL(string: raw))))
        }
    }
}
