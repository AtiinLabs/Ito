import SwiftUI

/// How first-run onboarding arranges itself, decided from the window alone.
nonisolated struct OnboardingLayout: Equatable, Sendable {
    enum Arrangement: Equatable, Sendable {
        /// Compact width: one full-width column.
        case singleColumn
        /// Regular width: one readable column of `readableColumnWidth`, with its controls at the column's edges.
        case readableColumn
        /// Wide: the welcome on the leading pane, the current step on the trailing pane. There is no Continue step.
        case twoPanes
    }

    /// Which action buttons stay on screen while the content scrolls under them.
    enum ActionPinning: Equatable, Sendable {
        /// The primary button and the secondary ones (Restore from Backup, Start Using Ito).
        case primaryAndSecondary
        /// Accessibility text sizes: only the primary button, so the pinned area never eats the screen.
        case primaryOnly
        /// Compact-height landscape: every button scrolls with the content.
        case none
    }

    static let readableColumnWidth: CGFloat = 540

    let arrangement: Arrangement
    let actionPinning: ActionPinning

    var pinsPrimaryAction: Bool { actionPinning != .none }
    var pinsSecondaryActions: Bool { actionPinning == .primaryAndSecondary }

    /// - Parameters:
    ///   - widthClass: The window's width class. Wide is treated as regular at accessibility text sizes, whatever
    ///     the caller passed, so two panes never squeeze accessibility text.
    ///   - isAccessibilitySize: Whether the Dynamic Type size is an accessibility size.
    ///   - verticalSizeClass: `.compact` for a landscape phone, whose short window scrolls its buttons too.
    static func make(
        widthClass: WidthClass,
        isAccessibilitySize: Bool,
        verticalSizeClass: UserInterfaceSizeClass?
    ) -> OnboardingLayout {
        let arrangement: Arrangement
        switch widthClass {
        case .compact: arrangement = .singleColumn
        case .regular: arrangement = .readableColumn
        case .wide: arrangement = isAccessibilitySize ? .readableColumn : .twoPanes
        }
        let pinning: ActionPinning
        if verticalSizeClass == .compact {
            pinning = .none
        } else if isAccessibilitySize {
            pinning = .primaryOnly
        } else if arrangement == .readableColumn {
            // Tall regular windows keep the actions next to the list, not at the window's bottom edge.
            pinning = .none
        } else {
            pinning = .primaryAndSecondary
        }
        return OnboardingLayout(arrangement: arrangement, actionPinning: pinning)
    }
}
