import CoreGraphics
import XCTest
@testable import Ito

final class PaneArrangementTests: XCTestCase {
    private let allArrangements: [PaneArrangement] = [.stack, .split, .detailOnly]

    func testPreferredArrangementFollowsWidthClass() {
        XCTAssertEqual(PaneArrangement.preferred(for: .compact), .stack)
        XCTAssertEqual(PaneArrangement.preferred(for: .regular), .stack)
        XCTAssertEqual(PaneArrangement.preferred(for: .wide), .split)
    }

    func testWithoutDetailEveryArrangementMovesToPreferred() {
        for widthClass in [WidthClass.compact, .regular, .wide] {
            for current in allArrangements {
                for isHeld in [false, true] {
                    XCTAssertEqual(
                        PaneArrangement.next(
                            from: current,
                            widthClass: widthClass,
                            hasDetail: false,
                            isDetailHeld: isHeld
                        ),
                        PaneArrangement.preferred(for: widthClass),
                        "current \(current), width \(widthClass), held \(isHeld)"
                    )
                }
            }
        }
    }

    func testUnheldDetailFollowsPreferredArrangement() {
        for current in allArrangements {
            XCTAssertEqual(
                PaneArrangement.next(from: current, widthClass: .wide, hasDetail: true, isDetailHeld: false),
                .split
            )
            XCTAssertEqual(
                PaneArrangement.next(from: current, widthClass: .compact, hasDetail: true, isDetailHeld: false),
                .stack
            )
        }
    }

    func testHeldDetailKeepsStackOnlyWhenAlreadyStackedAndWideWidthHeld() {
        XCTAssertEqual(
            PaneArrangement.next(from: .stack, widthClass: .wide, hasDetail: true, isDetailHeld: true),
            .stack
        )
        XCTAssertEqual(
            PaneArrangement.next(from: .split, widthClass: .wide, hasDetail: true, isDetailHeld: true),
            .split
        )
        XCTAssertEqual(
            PaneArrangement.next(from: .detailOnly, widthClass: .wide, hasDetail: true, isDetailHeld: true),
            .split
        )
    }

    func testHeldDetailFoldsSplitToDetailOnlyInsteadOfStack() {
        for widthClass in [WidthClass.compact, .regular] {
            XCTAssertEqual(
                PaneArrangement.next(from: .split, widthClass: widthClass, hasDetail: true, isDetailHeld: true),
                .detailOnly
            )
            XCTAssertEqual(
                PaneArrangement.next(from: .detailOnly, widthClass: widthClass, hasDetail: true, isDetailHeld: true),
                .detailOnly
            )
            XCTAssertEqual(
                PaneArrangement.next(from: .stack, widthClass: widthClass, hasDetail: true, isDetailHeld: true),
                .stack
            )
        }
    }

    func testReleasedHoldFoldsDetailOnlyToStack() {
        XCTAssertEqual(
            PaneArrangement.next(from: .detailOnly, widthClass: .compact, hasDetail: true, isDetailHeld: false),
            .stack
        )
    }

    func testReparentMatrixMarksOnlyStackSplitTransitions() {
        let reparenting: Set<String> = [
            "stack->split", "stack->detailOnly", "stack->listOnly",
            "split->stack", "detailOnly->stack", "listOnly->stack"
        ]
        for previous in allArrangements {
            for next in allArrangements {
                let key = "\(previous)->\(next)"
                XCTAssertEqual(
                    PaneArrangement.reparentsDetail(from: previous, to: next),
                    reparenting.contains(key),
                    key
                )
            }
        }
    }

    func testHoldStateDetailHeldRules() {
        XCTAssertTrue(PaneHoldState(modalHoldCount: 1, isRootCovered: false, isHostVisible: false).isDetailHeld)
        XCTAssertTrue(PaneHoldState(modalHoldCount: 0, isRootCovered: true, isHostVisible: true).isDetailHeld)
        XCTAssertFalse(PaneHoldState(modalHoldCount: 0, isRootCovered: true, isHostVisible: false).isDetailHeld)
        XCTAssertFalse(PaneHoldState(modalHoldCount: 0, isRootCovered: false, isHostVisible: true).isDetailHeld)
    }

    func testDuoSplitAllocatesOnlyTheUsableWidth() {
        let frames = PaneMetrics.frames(for: .split, availableWidth: 880, listWidthRule: .settings)

        XCTAssertEqual(frames.listWidth, 352)
        XCTAssertEqual(frames.detailLeading, frames.listWidth + PaneMetrics.dividerWidth)
        XCTAssertEqual(frames.detailLeading + frames.detailWidth, 880)
    }

    func testDuoSplitColumnsAreCompactWidthClass() {
        let frames = PaneMetrics.frames(for: .split, availableWidth: 880, listWidthRule: .settings)
        XCTAssertEqual(
            WidthClass.make(size: CGSize(width: frames.listWidth, height: 393), verticallyRegular: true),
            .compact
        )
        XCTAssertEqual(
            WidthClass.make(size: CGSize(width: frames.detailWidth, height: 393), verticallyRegular: true),
            .compact
        )
    }

    func testStackListSpansAvailableWidth() {
        let frames = PaneMetrics.frames(for: .stack, availableWidth: 880, listWidthRule: .settings)
        XCTAssertEqual(frames.listWidth, 880)
        XCTAssertEqual(frames.detailWidth, 0)
    }

    func testDetailOnlyDetailFillsAvailableWidth() {
        let frames = PaneMetrics.frames(for: .detailOnly, availableWidth: 880, listWidthRule: .settings)
        XCTAssertEqual(frames.detailWidth, 880)
        XCTAssertEqual(frames.detailLeading, 0)
    }

    func testSettingsListColumnClampsToMinimumAndMaximum() {
        let narrow = PaneMetrics.frames(for: .split, availableWidth: 629, listWidthRule: .settings)
        let wide = PaneMetrics.frames(for: .split, availableWidth: 1295, listWidthRule: .settings)
        XCTAssertEqual(narrow.listWidth, 340)
        XCTAssertEqual(wide.listWidth, 420)
    }

    func testBrowseListColumnClampsToItsOwnBand() {
        let narrow = PaneMetrics.frames(for: .split, availableWidth: 880, listWidthRule: .browse)
        let wide = PaneMetrics.frames(for: .split, availableWidth: 1295, listWidthRule: .browse)
        XCTAssertEqual(narrow.listWidth, 400)
        XCTAssertGreaterThanOrEqual(narrow.detailWidth, 450)
        XCTAssertEqual(wide.listWidth, 460)
    }

    func testLibraryDuoSplitKeepsThreeGridColumnsAndDetailRoom() {
        let frames = PaneMetrics.frames(for: .split, availableWidth: 880, listWidthRule: .library)
        XCTAssertEqual(frames.listWidth, 440)
        XCTAssertEqual(frames.detailLeading, 441)
        XCTAssertEqual(frames.detailWidth, 439)

        let listClass = WidthClass.make(size: CGSize(width: frames.listWidth, height: 393), verticallyRegular: true)
        XCTAssertEqual(listClass.spacing.gridColumns(forWidth: frames.listWidth).count, 3)
    }

    func testLibraryListFloorKeepsThreeGridColumnsAtNarrowWidths() {
        let floorWidth = PaneListWidthRule.library.minimum
        // Three compact columns win over two only from a 329 pt grid (cells of about 101.7 pt and 158.5 pt), plus 2 * 16 pt margins.
        XCTAssertEqual(floorWidth, 361)
        XCTAssertEqual(PaneListWidthRule.library.listWidth(forUsableWidth: 629), floorWidth)

        let floor = WidthClass.make(size: CGSize(width: floorWidth, height: 393), verticallyRegular: true)
        XCTAssertEqual(floor.spacing.gridColumns(forWidth: floorWidth).count, 3)

        let belowFloor = WidthClass.make(size: CGSize(width: floorWidth - 1, height: 393), verticallyRegular: true)
        XCTAssertEqual(belowFloor.spacing.gridColumns(forWidth: floorWidth - 1).count, 2)
    }

    func testLibraryListUsesHalfOfWideContainer() {
        let frames = PaneMetrics.frames(for: .split, availableWidth: 1295, listWidthRule: .library)
        XCTAssertEqual(frames.listWidth, 647.5)
        XCTAssertGreaterThanOrEqual(frames.detailWidth, 420)
    }

    func testStackLinkRuleClearsOnlyWhenPoppingStackDetail() {
        XCTAssertTrue(PaneStackLinkRule.clearsSelection(whenSetActive: false, arrangement: .stack))
        XCTAssertFalse(PaneStackLinkRule.clearsSelection(whenSetActive: false, arrangement: .split))
        XCTAssertFalse(PaneStackLinkRule.clearsSelection(whenSetActive: false, arrangement: .detailOnly))
        XCTAssertFalse(PaneStackLinkRule.clearsSelection(whenSetActive: true, arrangement: .stack))
        XCTAssertFalse(PaneStackLinkRule.clearsSelection(whenSetActive: true, arrangement: .split))
        XCTAssertFalse(PaneStackLinkRule.clearsSelection(whenSetActive: true, arrangement: .detailOnly))
    }
}
