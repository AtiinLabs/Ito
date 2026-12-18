import SwiftUI
import XCTest
@testable import Ito

final class OnboardingLayoutTests: XCTestCase {
    private func layout(
        _ size: CGSize,
        accessibility: Bool = false,
        vertical: UserInterfaceSizeClass = .regular
    ) -> OnboardingLayout {
        let widthClass = WidthClass.make(
            size: size,
            verticallyRegular: vertical == .regular,
            dynamicTypeSize: accessibility ? .accessibility3 : .large
        )
        return OnboardingLayout.make(
            widthClass: widthClass,
            isAccessibilitySize: accessibility,
            verticalSizeClass: vertical
        )
    }

    func testPhonesAndTheFoldedDuoUseOneFullWidthColumn() {
        XCTAssertEqual(layout(CGSize(width: 375, height: 667)).arrangement, .singleColumn)
        XCTAssertEqual(layout(CGSize(width: 466, height: 678)).arrangement, .singleColumn)
    }

    func testPortraitUnfoldedDuoAndIPadUseOneReadableColumn() {
        XCTAssertEqual(layout(CGSize(width: 669, height: 951)).arrangement, .readableColumn)
        XCTAssertEqual(layout(CGSize(width: 768, height: 1024)).arrangement, .readableColumn)
        XCTAssertEqual(OnboardingLayout.readableColumnWidth, 540)
    }

    func testLandscapeUnfoldedDuoAndIPadUseTwoPanes() {
        XCTAssertEqual(layout(CGSize(width: 951, height: 669)).arrangement, .twoPanes)
        XCTAssertEqual(layout(CGSize(width: 1024, height: 768)).arrangement, .twoPanes)
    }

    func testAccessibilitySizesNeverGetTwoPanes() {
        XCTAssertEqual(layout(CGSize(width: 951, height: 669), accessibility: true).arrangement, .readableColumn)
        XCTAssertEqual(layout(CGSize(width: 1024, height: 768), accessibility: true).arrangement, .readableColumn)
        // Even when a caller passes wide itself.
        XCTAssertEqual(
            OnboardingLayout.make(widthClass: .wide, isAccessibilitySize: true, verticalSizeClass: .regular).arrangement,
            .readableColumn
        )
    }

    func testNarrowSplitViewUsesThePhoneLayout() {
        XCTAssertEqual(layout(CGSize(width: 507, height: 1024)).arrangement, .singleColumn)
    }

    func testPrimaryAndSecondaryActionsArePinnedAtNormalSizes() {
        let normal = layout(CGSize(width: 375, height: 667))

        XCTAssertEqual(normal.actionPinning, .primaryAndSecondary)
        XCTAssertTrue(normal.pinsPrimaryAction)
        XCTAssertTrue(normal.pinsSecondaryActions)
    }

    func testRegularColumnKeepsActionsWithTheList() {
        let regular = layout(CGSize(width: 669, height: 951))
        XCTAssertEqual(regular.actionPinning, .none)
    }

    func testOnlyThePrimaryButtonIsPinnedAtAccessibilitySizes() {
        let accessibility = layout(CGSize(width: 375, height: 667), accessibility: true)

        XCTAssertEqual(accessibility.actionPinning, .primaryOnly)
        XCTAssertTrue(accessibility.pinsPrimaryAction)
        XCTAssertFalse(accessibility.pinsSecondaryActions)
    }

    func testEveryButtonScrollsInACompactHeightWindow() {
        let landscapePhone = layout(CGSize(width: 667, height: 375), vertical: .compact)

        XCTAssertEqual(landscapePhone.arrangement, .singleColumn)
        XCTAssertEqual(landscapePhone.actionPinning, .none)
        XCTAssertFalse(landscapePhone.pinsPrimaryAction)
        XCTAssertFalse(landscapePhone.pinsSecondaryActions)
    }
}
