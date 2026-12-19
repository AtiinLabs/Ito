import SwiftUI

/// A full-width prominent button, the primary action of an onboarding step.
struct OnboardingPrimaryButton<Label: View>: View {
    let isEnabled: Bool
    let action: () -> Void
    private let label: Label

    init(isEnabled: Bool = true, action: @escaping () -> Void, @ViewBuilder label: () -> Label) {
        self.isEnabled = isEnabled
        self.action = action
        self.label = label()
    }

    var body: some View {
        Button(action: action) {
            label
                .font(.headline)
                .frame(maxWidth: .infinity)
        }
        .itoProminentButtonStyle()
        .controlSize(.large)
        .disabled(!isEnabled)
    }
}

/// A plain, full-width secondary action under the primary button.
struct OnboardingSecondaryButton<Label: View>: View {
    let action: () -> Void
    private let label: Label

    init(action: @escaping () -> Void, @ViewBuilder label: () -> Label) {
        self.action = action
        self.label = label()
    }

    var body: some View {
        Button(action: action) {
            label
                .frame(maxWidth: .infinity, minHeight: 44)
        }
    }
}

/// One step's scrolling content with its action buttons.
///
/// By default the primary button, and the secondary ones, stay pinned under the content on a bar. At accessibility
/// text sizes only the primary button is pinned and the secondary ones scroll at the end of the content; in a short
/// window every button scrolls.
struct OnboardingStepScaffold<Content: View, Primary: View, Secondary: View, Footnote: View>: View {
    let layout: OnboardingLayout
    private let content: Content
    private let primary: Primary
    private let secondary: Secondary
    private let footnote: Footnote

    init(
        layout: OnboardingLayout,
        @ViewBuilder content: () -> Content,
        @ViewBuilder primary: () -> Primary,
        @ViewBuilder secondary: () -> Secondary,
        @ViewBuilder footnote: () -> Footnote
    ) {
        self.layout = layout
        self.content = content()
        self.primary = primary()
        self.secondary = secondary()
        self.footnote = footnote()
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                content
                    .frame(maxWidth: .infinity)
                if !layout.pinsPrimaryAction {
                    primary
                }
                if !layout.pinsSecondaryActions {
                    secondary
                }
                if !layout.pinsSecondaryActions {
                    footnote
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if layout.pinsPrimaryAction {
                VStack(spacing: 8) {
                    primary
                    if layout.pinsSecondaryActions {
                        secondary
                    }
                    if layout.pinsSecondaryActions {
                        footnote
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity)
                .background(.bar)
            }
        }
    }
}

extension OnboardingStepScaffold where Secondary == EmptyView {
    init(
        layout: OnboardingLayout,
        @ViewBuilder content: () -> Content,
        @ViewBuilder primary: () -> Primary,
        @ViewBuilder footnote: () -> Footnote
    ) {
        self.init(layout: layout, content: content, primary: primary, secondary: { EmptyView() }, footnote: footnote)
    }
}

/// The footnote line under an action: small, secondary, centered.
struct OnboardingFootnote: View {
    private let text: Text

    init(_ text: Text) {
        self.text = text
    }

    var body: some View {
        text
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
    }
}
