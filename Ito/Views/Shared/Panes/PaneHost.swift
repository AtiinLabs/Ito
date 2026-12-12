import Combine
import SwiftUI

/// A detail root kept alive while its selection is shown, so SwiftUI does not rebuild
/// the detail when the arrangement re-parents it.
@MainActor
final class RetainedPaneRoot {
    let key: AnyHashable
    let view: AnyView
    var hasAppeared = false
    private(set) var isReleased = false

    init(key: AnyHashable, view: AnyView) {
        self.key = key
        self.view = view
    }

    func release() {
        isReleased = true
    }
}

/// Arrangement, coverage and detail retention for one `PaneHost`.
@MainActor
final class PaneHostState: ObservableObject {
    /// `nil` until the first layout pass; the host renders `.stack` until then.
    @Published private(set) var arrangement: PaneArrangement?

    /// Whether the user requested one column while the window has room for two.
    @Published private(set) var isSecondaryHidden = false

    let lifecycle = PaneLifecycleRegistry()
    private(set) var holdTokens: Set<UUID> = []
    private(set) var isRootCovered = false
    private(set) var isHostVisible = false
    private(set) var currentRoot: RetainedPaneRoot?

    private var widthClass: WidthClass = .compact
    private let toggleMode: PaneSplitToggleMode
    private var hasDetail = false
    private var willCollapse: () -> Void = {}

    init(toggleMode: PaneSplitToggleMode = .toggleList) {
        self.toggleMode = toggleMode
    }

    var canToggle: Bool {
        arrangement == .split || (toggleMode == .toggleDetail && arrangement == .stack && isSecondaryHidden)
    }

    var displayedArrangement: PaneArrangement {
        if toggleMode == .toggleList, arrangement == .split, isSecondaryHidden {
            return .detailOnly
        }
        return arrangement ?? .stack
    }

    var holdSink: PaneHoldSink {
        PaneHoldSink { [weak self] token, active in
            self?.setModalHold(token, active: active)
        }
    }

    var stackLinkDestination: AnyView {
        guard let currentRoot else { return AnyView(EmptyView()) }
        return AnyView(PaneDetailRootView(root: currentRoot, state: self))
    }

    private var holdState: PaneHoldState {
        PaneHoldState(
            modalHoldCount: holdTokens.count,
            isRootCovered: isRootCovered,
            isHostVisible: isHostVisible
        )
    }

    func update(widthClass: WidthClass, hasDetail: Bool, willCollapse: @escaping () -> Void) {
        self.widthClass = widthClass
        self.hasDetail = hasDetail
        self.willCollapse = willCollapse
        if toggleMode == .toggleDetail, widthClass != .wide, isSecondaryHidden {
            isSecondaryHidden = false
        }
        recompute()
    }

    func setModalHold(_ token: UUID, active: Bool) {
        if active {
            holdTokens.insert(token)
        } else {
            holdTokens.remove(token)
        }
        recompute()
    }

    func rootPresenceDidChange() {
        isRootCovered = currentRoot.map { $0.hasAppeared && !lifecycle.isPresent($0) } ?? false
        recompute()
    }

    func hostVisibilityDidChange(_ visible: Bool) {
        isHostVisible = visible
        if !visible {
            lifecycle.flushPending()
        }
        recompute()
    }

    /// Browse and Settings expand details; Library switches to the same stack used on a narrow window.
    func setSecondaryHidden(_ hidden: Bool) {
        guard canToggle, hidden != isSecondaryHidden else { return }
        isSecondaryHidden = hidden
        recompute()
    }

    /// Settle the outgoing root's pending disappear and discard its coverage.
    func selectionDidChange(hasDetail: Bool) {
        lifecycle.flushPending()
        isRootCovered = false
        self.hasDetail = hasDetail
        recompute()
    }

    /// Returns the retained root for `key`, building it once per selection. A `nil` key
    /// releases the current root.
    func root(for key: AnyHashable?, make: () -> AnyView = { AnyView(EmptyView()) }) -> RetainedPaneRoot? {
        guard let key else {
            currentRoot?.release()
            currentRoot = nil
            return nil
        }
        if let currentRoot, currentRoot.key == key, !currentRoot.isReleased {
            return currentRoot
        }
        currentRoot?.release()
        let root = RetainedPaneRoot(key: key, view: make())
        currentRoot = root
        return root
    }

    private func recompute() {
        let previous = arrangement
        let base = previous ?? .stack
        let layoutWidthClass = toggleMode == .toggleDetail && isSecondaryHidden ? .regular : widthClass
        let next = PaneArrangement.next(
            from: base,
            widthClass: layoutWidthClass,
            hasDetail: hasDetail,
            isDetailHeld: holdState.isDetailHeld
        )
        guard next != previous else { return }
        if let previous, hasDetail, PaneArrangement.reparentsDetail(from: previous, to: next) {
            lifecycle.beginHandover()
        }
        if next == .stack, hasDetail, base != .stack {
            willCollapse()
        }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            arrangement = next
            if toggleMode == .toggleList, next != .split {
                isSecondaryHidden = false
            }
        }
    }
}

/// Lets the host present a stack-mode detail through a `NavigationLink` owned by the list.
@MainActor
struct PaneStackLink {
    let isActive: Binding<Bool>
    let destination: AnyView
    let selectionID: AnyHashable?
}

/// Forwards a modal hold from a descendant to the host that owns the detail.
nonisolated struct PaneHoldSink: Sendable {
    let setHold: @MainActor @Sendable (UUID, Bool) -> Void
}

private struct PaneDetailRootView: View {
    let root: RetainedPaneRoot
    let state: PaneHostState

    var body: some View {
        root.view.paneLifecycle(
            owner: root,
            onAppear: {
                root.hasAppeared = true
                state.rootPresenceDidChange()
            },
            onDisappear: {
                state.rootPresenceDidChange()
            }
        )
    }
}

/// A list/detail surface that is one column on compact widths and two columns on wide
/// widths. The list is always the leading column; `navigator` owns the detail selection.
struct PaneHost<Selection: Hashable, ListRoot: View, Detail: View>: View {
    @ObservedObject private var navigator: PaneNavigator<Selection>
    @StateObject private var state: PaneHostState
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let placeholder: PanePlaceholder
    private let willCollapse: () -> Void
    private let listWidthRule: PaneListWidthRule
    private let splitToggleMode: PaneSplitToggleMode
    private let list: () -> ListRoot
    private let detail: (Selection) -> Detail

    init(
        navigator: PaneNavigator<Selection>,
        placeholder: PanePlaceholder,
        listWidthRule: PaneListWidthRule,
        splitToggleMode: PaneSplitToggleMode = .toggleList,
        willCollapse: @escaping () -> Void = {},
        @ViewBuilder list: @escaping () -> ListRoot,
        detail: @escaping (Selection) -> Detail
    ) {
        _navigator = ObservedObject(wrappedValue: navigator)
        _state = StateObject(wrappedValue: PaneHostState(toggleMode: splitToggleMode))
        self.placeholder = placeholder
        self.willCollapse = willCollapse
        self.listWidthRule = listWidthRule
        self.splitToggleMode = splitToggleMode
        self.list = list
        self.detail = detail
    }

    var body: some View {
        GeometryReader { proxy in
            layout(proxy)
        }
        .onDisappear {
            state.hostVisibilityDidChange(false)
        }
    }

    @ViewBuilder
    private func layout(_ proxy: GeometryProxy) -> some View {
        let arrangement = state.arrangement ?? .stack
        let presented = state.displayedArrangement
        let frames = PaneMetrics.frames(
            for: presented,
            availableWidth: proxy.size.width,
            listWidthRule: listWidthRule
        )
        let widthClass = WidthClass.make(
            size: proxy.size,
            verticallyRegular: verticalSizeClass == .regular,
            dynamicTypeSize: dynamicTypeSize
        )
        let placesToggleInSideRail = splitToggleMode == .toggleDetail && usesSideRail
        let selectionKey: AnyHashable? = navigator.selection.map { AnyHashable($0) }
        let root = retainedRoot()
        let stackLink = PaneStackLink(
            isActive: Binding(
                get: {
                    (state.arrangement ?? .stack) == .stack && navigator.selection != nil
                },
                set: { active in
                    if PaneStackLinkRule.clearsSelection(
                        whenSetActive: active,
                        arrangement: state.arrangement ?? .stack
                    ) {
                        navigator.clearSelection()
                    }
                }
            ),
            destination: state.stackLinkDestination,
            selectionID: selectionKey
        )

        ZStack(alignment: .topLeading) {
            NavigationView {
                GeometryReader { column in
                    // Reclaim only the interval between the list's viewport and the divider.
                    // The enclosing host already reserves the system rail at its outside edge.
                    let innerInset = presented == .split ? max(frames.listWidth - column.size.width, 0) : 0
                    withPaneToggle(list(), enabled: state.canToggle && splitToggleMode == .toggleDetail && !placesToggleInSideRail)
                        .padding(.trailing, -innerInset)
                }
            }
            .navigationViewStyle(.stack)
            .frame(width: frames.listWidth)
            .opacity(presented == .detailOnly ? 0 : 1)
            .accessibilityHidden(presented == .detailOnly)
            .allowsHitTesting(presented != .detailOnly)
            .environment(\.paneArrangement, arrangement)
            .environment(\.paneShowsSelection, presented == .split)
            .environment(\.paneLifecycleRegistry, state.lifecycle)
            .environment(\.paneHoldSink, state.holdSink)
            .environment(\.paneStackLink, stackLink)

            if presented == .split {
                Rectangle()
                    .fill(Color(.separator))
                    .frame(width: PaneMetrics.dividerWidth)
                    .frame(maxHeight: .infinity)
                    .padding(.leading, frames.listWidth)
            }

            if arrangement != .stack {
                NavigationView {
                    withPaneToggle(
                        Group {
                            if let root {
                                PaneDetailRootView(root: root, state: state)
                            } else {
                                placeholder
                            }
                        },
                        enabled: arrangement == .split && splitToggleMode == .toggleList
                    )
                }
                .navigationViewStyle(.stack)
                .id(selectionKey)
                .frame(width: frames.detailWidth)
                .background(Color(.systemBackground))
                .padding(.leading, frames.detailLeading)
                .environment(\.paneArrangement, presented)
                .environment(\.paneShowsSelection, presented == .split)
                .environment(\.paneLifecycleRegistry, state.lifecycle)
                .environment(\.paneHoldSink, state.holdSink)
            }
        }
        .overlay(alignment: .topTrailing) {
            if state.canToggle && placesToggleInSideRail {
                // Keep one control above the tab rail, independent of either pane's toolbar.
                // A pushed series uses the first rail slot for the system Back button.
                sideRailToggle
                    .padding(.top, arrangement == .stack && navigator.selection != nil ? 184 : 124)
                    .padding(.trailing, 24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .ignoresSafeArea(.container, edges: .trailing)
            }
        }
        .onAppear {
            state.hostVisibilityDidChange(true)
            state.update(widthClass: widthClass, hasDetail: navigator.selection != nil, willCollapse: willCollapse)
        }
        .onChange(of: widthClass) { newValue in
            state.update(widthClass: newValue, hasDetail: navigator.selection != nil, willCollapse: willCollapse)
        }
        .onChange(of: navigator.selection) { selection in
            state.selectionDidChange(hasDetail: selection != nil)
        }
    }

    private func retainedRoot() -> RetainedPaneRoot? {
        guard let selection = navigator.selection else {
            return state.root(for: nil)
        }
        return state.root(for: AnyHashable(selection)) { AnyView(detail(selection)) }
    }

    private var usesSideRail: Bool {
        if #available(iOS 27.0, *) {
            return UIDevice.current.userInterfaceIdiom == .phone
        }
        return false
    }

    @ViewBuilder
    private var sideRailToggle: some View {
        if #available(iOS 26.0, *) {
            toggleButton(inSideRail: true)
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
        }
    }

    private func withPaneToggle<Content: View>(_ content: Content, enabled: Bool) -> some View {
        content.toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                if enabled {
                    toggleButton()
                }
            }
        }
    }

    private func toggleButton(inSideRail: Bool = false) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : Animation.default) {
                let hidden = !state.isSecondaryHidden
                if hidden, splitToggleMode == .toggleDetail, navigator.selection != nil {
                    navigator.clearSelection()
                    state.selectionDidChange(hasDetail: false)
                }
                state.setSecondaryHidden(hidden)
            }
        } label: {
            let symbol = Image(systemName: paneToggleSymbol)
            if inSideRail {
                symbol
                    .font(.system(size: 20))
                    .frame(width: 48, height: 48)
                    .contentShape(Circle())
            } else {
                symbol
            }
        }
        .accessibilityLabel(paneToggleTitle)
        .help(paneToggleTitle)
        .keyboardShortcut("s", modifiers: [.command, .control])
    }

    private var paneToggleSymbol: String {
        switch splitToggleMode {
        case .toggleList: "sidebar.leading"
        case .toggleDetail: state.isSecondaryHidden ? "sidebar.trailing" : "arrow.up.left.and.arrow.down.right"
        }
    }

    private var paneToggleTitle: Text {
        splitToggleMode == .toggleList ? listToggleTitle : detailToggleTitle
    }

    private var listToggleTitle: Text {
        state.isSecondaryHidden
            ? Text("Show List", comment: "Toolbar button that reveals the list column beside the detail.")
            : Text("Hide List", comment: "Toolbar button that hides the list column so the detail fills the width.")
    }

    private var detailToggleTitle: Text {
        state.isSecondaryHidden
            ? Text("Show Details", comment: "Toolbar button that reveals the detail column beside the list.")
            : Text("Hide Details", comment: "Toolbar button that hides the detail column so the list fills the width.")
    }
}

extension View {
    /// Pushes the list's detail link when the host is in stack arrangement. Attach it
    /// to the list that owns the selection.
    func paneDetailLink(isEnabled: Bool) -> some View {
        modifier(PaneDetailLinkModifier(isEnabled: isEnabled))
    }

    /// Reports that this view is presenting a modal that must keep the detail on screen.
    func paneHold(_ isPresenting: Bool) -> some View {
        modifier(PaneHoldModifier(isPresenting: isPresenting))
    }
}

private struct PaneDetailLinkModifier: ViewModifier {
    let isEnabled: Bool

    @Environment(\.paneStackLink) private var stackLink

    func body(content: Content) -> some View {
        if isEnabled, let stackLink {
            content.background {
                NavigationLink(isActive: stackLink.isActive, destination: { stackLink.destination }) {
                    EmptyView()
                }
                .id(stackLink.selectionID)
            }
        } else {
            content
        }
    }
}

private struct PaneHoldModifier: ViewModifier {
    let isPresenting: Bool

    @Environment(\.paneHoldSink) private var sink
    @State private var token = UUID()

    func body(content: Content) -> some View {
        content
            .onAppear {
                sink.setHold(token, isPresenting)
            }
            .onChange(of: isPresenting) { newValue in
                sink.setHold(token, newValue)
            }
            .onDisappear {
                sink.setHold(token, false)
            }
    }
}

struct PanePlaceholder: View {
    let systemImage: String
    let title: Text
    let message: Text

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.largeTitle)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            title
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
            message
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("paneEmptyDetail")
    }
}

/// A list row that marks the selected detail when the list and detail share the screen.
struct PaneSelectionButton<Label: View>: View {
    let isSelected: Bool
    let action: () -> Void
    let label: () -> Label

    @Environment(\.paneShowsSelection) private var showsSelection

    init(isSelected: Bool, action: @escaping () -> Void, @ViewBuilder label: @escaping () -> Label) {
        self.isSelected = isSelected
        self.action = action
        self.label = label
    }

    var body: some View {
        let marksSelection = isSelected && showsSelection
        // A light accent tint: the system fills barely show on a grouped list, least of all in dark mode.
        let rowBackground: Color? = marksSelection ? Color.accentColor.opacity(0.2) : nil
        let traits: AccessibilityTraits = marksSelection ? .isSelected : []
        Button(action: action) {
            HStack {
                label()
                Spacer(minLength: 0)
                if !showsSelection {
                    Image(systemName: "chevron.forward")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .listRowBackground(rowBackground)
        .accessibilityAddTraits(traits)
    }
}

private nonisolated struct PaneStackLinkKey: EnvironmentKey {
    static let defaultValue: PaneStackLink? = nil
}

private nonisolated struct PaneArrangementKey: EnvironmentKey {
    static let defaultValue: PaneArrangement = .stack
}

private nonisolated struct PaneShowsSelectionKey: EnvironmentKey {
    static let defaultValue = false
}

private nonisolated struct PaneHoldSinkKey: EnvironmentKey {
    static let defaultValue = PaneHoldSink(setHold: { _, _ in })
}

private extension EnvironmentValues {
    var paneStackLink: PaneStackLink? {
        get { self[PaneStackLinkKey.self] }
        set { self[PaneStackLinkKey.self] = newValue }
    }

    var paneHoldSink: PaneHoldSink {
        get { self[PaneHoldSinkKey.self] }
        set { self[PaneHoldSinkKey.self] = newValue }
    }
}

extension EnvironmentValues {
    var paneArrangement: PaneArrangement {
        get { self[PaneArrangementKey.self] }
        set { self[PaneArrangementKey.self] = newValue }
    }

    var paneShowsSelection: Bool {
        get { self[PaneShowsSelectionKey.self] }
        set { self[PaneShowsSelectionKey.self] = newValue }
    }
}
