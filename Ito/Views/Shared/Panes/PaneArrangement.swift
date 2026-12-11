import CoreGraphics

/// How the split-mode sidebar toggle behaves for a `PaneHost`.
nonisolated enum PaneSplitToggleMode: Equatable, Sendable {
    /// Hides the list column so the detail fills the width (Browse, Settings).
    case toggleList
    /// Switches to full-width list and detail navigation (Library).
    case toggleDetail
}

/// How a list/detail surface lays out its two columns for the current width.
nonisolated enum PaneArrangement: Equatable, Sendable {
    /// One column; a selected detail is pushed onto the list's stack.
    case stack
    /// Two side-by-side columns: list and detail.
    case split
    /// Detail fills the width while a modal or covering screen holds it, or the user hid the list.
    case detailOnly

    static func preferred(for widthClass: WidthClass) -> PaneArrangement {
        widthClass == .wide ? .split : .stack
    }

    /// The arrangement the surface moves to next. A held detail keeps the surface
    /// on its current arrangement instead of unfolding under the covering screen.
    static func next(
        from current: PaneArrangement,
        widthClass: WidthClass,
        hasDetail: Bool,
        isDetailHeld: Bool
    ) -> PaneArrangement {
        let target = preferred(for: widthClass)
        guard hasDetail else { return target }
        switch target {
        case .split:
            return current == .stack && isDetailHeld ? .stack : .split
        case .stack, .detailOnly:
            return isDetailHeld && current != .stack ? .detailOnly : .stack
        }
    }

    /// Whether moving between two arrangements re-parents the detail view hierarchy,
    /// which re-runs the detail's appear and disappear lifecycle unless it is handed over.
    static func reparentsDetail(from previous: PaneArrangement, to next: PaneArrangement) -> Bool {
        switch (previous, next) {
        case (.stack, .split), (.stack, .detailOnly), (.split, .stack), (.detailOnly, .stack):
            return true
        case (.stack, .stack), (.split, .split), (.split, .detailOnly), (.detailOnly, .split), (.detailOnly, .detailOnly):
            return false
        }
    }
}

/// The inputs that decide whether the detail is held on screen.
nonisolated struct PaneHoldState: Equatable, Sendable {
    var modalHoldCount: Int
    var isRootCovered: Bool
    var isHostVisible: Bool

    var isDetailHeld: Bool {
        modalHoldCount > 0 || (isRootCovered && isHostVisible)
    }
}

nonisolated struct PaneColumnFrames: Equatable, Sendable {
    let listWidth: CGFloat
    let detailLeading: CGFloat
    let detailWidth: CGFloat
}

/// How a split arrangement divides usable width between its list and detail columns.
nonisolated struct PaneListWidthRule: Equatable, Sendable {
    /// Share of the usable width given to the list column before clamping.
    let fraction: CGFloat
    let minimum: CGFloat
    let maximum: CGFloat

    /// Settings: 40% of the usable width, clamped to 340...420 points.
    static let settings = PaneListWidthRule(fraction: 0.4, minimum: 340, maximum: 420)

    /// Browse: 42% of the usable width, clamped to 400...460 points, so source names fit on one
    /// line and the source home keeps room beside the list.
    static let browse = PaneListWidthRule(fraction: 0.42, minimum: 400, maximum: 460)

    /// Library: half the usable width, never narrower than the narrowest list width at which the
    /// compact grid lays out three columns. That floor is derived from `AdaptiveGridMetrics`, so it
    /// follows the grid's own column choice.
    static let library = PaneListWidthRule(
        fraction: 0.5,
        minimum: narrowestListWidth(
            forColumns: 3,
            spacing: LayoutSpacing.compact.gridSpacing,
            margin: LayoutSpacing.compact.margin
        ),
        maximum: .infinity
    )

    /// The narrowest list width at which the grid, inset by `margin` on each side, has `columns` columns.
    /// The search starts at the narrowest grid that could hold `columns` cells at the minimum size
    /// and steps up one point at a time.
    private static func narrowestListWidth(forColumns columns: Int, spacing: CGFloat, margin: CGFloat) -> CGFloat {
        let start = (CGFloat(columns) * AdaptiveGridMetrics.minimumCellWidth + spacing * CGFloat(columns - 1)).rounded(.up)
        for offset in 0...1000 {
            let grid = start + CGFloat(offset)
            if AdaptiveGridMetrics.columnCount(forWidth: grid, spacing: spacing) == columns {
                return grid + 2 * margin
            }
        }
        preconditionFailure("No list width lays out \(columns) grid columns")
    }

    func listWidth(forUsableWidth usableWidth: CGFloat) -> CGFloat {
        min(max(usableWidth * fraction, minimum), maximum)
    }
}

nonisolated enum PaneMetrics {
    static let dividerWidth: CGFloat = 1

    /// Both columns are laid out inside the host's safe area. A system inset belongs to
    /// the outside of the host, not to the edge between its two navigation views.
    static func frames(
        for arrangement: PaneArrangement,
        availableWidth: CGFloat,
        listWidthRule: PaneListWidthRule
    ) -> PaneColumnFrames {
        let listWidth = min(listWidthRule.listWidth(forUsableWidth: availableWidth), availableWidth)
        let detailLeading = min(listWidth + dividerWidth, availableWidth)
        let detailWidth = availableWidth - detailLeading
        switch arrangement {
        case .stack:
            return PaneColumnFrames(listWidth: availableWidth, detailLeading: 0, detailWidth: 0)
        case .split:
            return PaneColumnFrames(listWidth: listWidth, detailLeading: detailLeading, detailWidth: detailWidth)
        case .detailOnly:
            return PaneColumnFrames(listWidth: listWidth, detailLeading: 0, detailWidth: availableWidth)
        }
    }
}

nonisolated enum PaneStackLinkRule {
    /// Popping the stack-mode detail clears the selection, so returning to the list
    /// does not re-push the old detail. Only the stack arrangement pushes details.
    static func clearsSelection(whenSetActive isActive: Bool, arrangement: PaneArrangement) -> Bool {
        !isActive && arrangement == .stack
    }
}
