import SwiftUI

/// Editor for the user's subtitle appearance: live preview, presets, and per-section controls.
struct VideoSubtitleAppearanceView: View {
    @Binding var appearance: VideoSubtitleAppearance

    private static let sampleCues = [
        VTTCue(
            start: 0,
            end: 1,
            runs: [
                VTTRun(
                    text: String(
                        localized: "Chapter One",
                        bundle: AppLocalization.bundle,
                        locale: AppLocalization.locale,
                        comment: "Sample on-screen sign shown at the top of the subtitle appearance preview"
                    ),
                    isItalic: false,
                    isBold: true,
                    isUnderlined: false
                )
            ],
            placement: .top
        ),
        VTTCue(
            start: 0,
            end: 1,
            runs: [
                VTTRun(
                    text: String(
                        localized: "Subtitles will look like this.",
                        bundle: AppLocalization.bundle,
                        locale: AppLocalization.locale,
                        comment: "Sample spoken line shown in the subtitle appearance preview"
                    ) + "\n",
                    isItalic: false,
                    isBold: false,
                    isUnderlined: false
                ),
                VTTRun(
                    text: String(
                        localized: "A thought or narration in italics.",
                        bundle: AppLocalization.bundle,
                        locale: AppLocalization.locale,
                        comment: "Sample italic line shown in the subtitle appearance preview"
                    ),
                    isItalic: true,
                    isBold: false,
                    isUnderlined: false
                )
            ],
            placement: .bottom
        )
    ]

    var body: some View {
        let system = VideoSubtitleStyle.current()
        Form {
            previewSection(system: system)
            presetsSection(system: system)
            textSection
            outlineSection
            backgroundSection
            positionSection
            subtitleStylingSection
            systemSection
            resetSection
        }
        .navigationTitle(Text("Subtitle Appearance", comment: "Navigation title for the subtitle appearance editor"))
    }

    private func previewSection(system: VideoSubtitleStyle) -> some View {
        let style = system.applying(appearance)
        return Section {
            ZStack {
                LinearGradient(colors: [Color(white: 0.22), Color(white: 0.05)], startPoint: .top, endPoint: .bottom)
                VideoSubtitleOverlay(
                    cues: Self.sampleCues,
                    style: style,
                    controlsVisible: false
                )
            }
            .frame(height: 220)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
            if Self.isLowContrast(style) {
                Label(
                    String(
                        localized: "May be hard to read on bright scenes",
                        bundle: AppLocalization.bundle,
                        locale: AppLocalization.locale,
                        comment: "Warning shown under the subtitle appearance preview when text has no outline and no background box"
                    ),
                    systemImage: "exclamationmark.triangle"
                )
                .font(.footnote)
                .foregroundColor(.secondary)
            }
        }
    }

    /// No outline and no background box: text on a bright scene can fall below readable contrast.
    private static func isLowContrast(_ style: VideoSubtitleStyle) -> Bool {
        style.textEdgeStyle == .none && style.uiWindowColor.cgColor.alpha == 0
    }

    private func presetsSection(system: VideoSubtitleStyle) -> some View {
        Section(header: Text("Presets", comment: "Section header for subtitle appearance presets")) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(VideoSubtitlePreset.allCases) { preset in
                        presetButton(preset, system: system)
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    private func presetButton(_ preset: VideoSubtitlePreset, system: VideoSubtitleStyle) -> some View {
        let look = preset.appearance(keepingLayoutOf: appearance)
        let style = system.applying(look)
        return Button {
            appearance = look
        } label: {
            VStack(spacing: 6) {
                Text(verbatim: "Aa")
                    .font(Font(style.font(pointSize: 22, italic: false, bold: false)))
                    .foregroundColor(Color(style.uiTextColor))
                    .frame(width: 84, height: 56)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(white: 0.2)))
                    .accessibilityHidden(true)
                Text(verbatim: preset.title)
                    .font(.caption)
                    .foregroundColor(.primary)
            }
        }
        .buttonStyle(.plain)
    }

    private var textSection: some View {
        Section(header: Text("Text", comment: "Section header for subtitle text settings")) {
            NavigationLink {
                VideoSubtitleFontPicker(fontFamily: lookBinding(\.fontFamily))
            } label: {
                HStack {
                    Text("Font", comment: "Row label that opens the subtitle font list")
                    Spacer()
                    Text(verbatim: appearance.fontFamily.displayName)
                        .foregroundColor(.secondary)
                }
            }
            Picker(selection: lookBinding(\.fontWeight)) {
                ForEach(VideoSubtitleFontWeight.allCases) { weight in
                    Text(weightTitle(weight)).tag(weight)
                }
            } label: {
                Text("Weight", comment: "Label for the subtitle font weight picker")
            }
            .pickerStyle(.segmented)
            VideoSubtitleSliderRow(
                title: Text("Size", comment: "Label for the subtitle font size slider"),
                value: lookBinding(\.fontSize),
                range: 12...48,
                step: 1,
                display: { String(format: "%.0f", $0) },
                accessibilityID: "videoSubtitleFontSize"
            )
            VideoSubtitleColorRow(
                title: Text("Text Color", comment: "Label for the subtitle text color swatches"),
                color: lookBinding(\.textColor)
            )
        }
    }

    private var outlineSection: some View {
        Section(header: Text("Outline & Shadow", comment: "Section header for subtitle outline and shadow settings")) {
            Picker(selection: edgeChoice) {
                ForEach(EdgeChoice.allCases) { choice in
                    Text(choice.title).tag(choice)
                }
            } label: {
                Text("Style", comment: "Label for the subtitle text edge style picker")
            }
            .pickerStyle(.segmented)
            if appearance.textEdgeStyle == .outline {
                VideoSubtitleSliderRow(
                    title: Text("Width", comment: "Label for the subtitle outline width slider"),
                    value: lookBinding(\.outlineWidth),
                    range: 1...6,
                    step: 0.5,
                    display: { String(format: "%.1f", $0) }
                )
                VideoSubtitleColorRow(
                    title: Text("Outline Color", comment: "Label for the subtitle outline color swatches"),
                    color: lookBinding(\.edgeColor)
                )
            }
        }
    }

    private var backgroundSection: some View {
        Section(header: Text("Background", comment: "Section header for the subtitle background box")) {
            VideoSubtitleColorRow(
                title: Text("Background Color", comment: "Label for the subtitle background color swatches"),
                color: lookBinding(\.backgroundColor)
            )
            VideoSubtitleSliderRow(
                title: Text("Opacity", comment: "Label for the subtitle background opacity slider"),
                value: lookBinding(\.backgroundOpacity),
                range: 0...1,
                step: 0.05,
                display: { String(format: "%.0f%%", $0 * 100) }
            )
            VideoSubtitleSliderRow(
                title: Text("Corner Radius", comment: "Label for the subtitle background corner radius slider"),
                value: lookBinding(\.backgroundCornerRadius),
                range: 0...16,
                step: 1,
                display: { String(format: "%.0f", $0) }
            )
        }
    }

    private var positionSection: some View {
        Section(header: Text("Position", comment: "Section header for subtitle position settings")) {
            Picker(selection: setting(\.placement)) {
                ForEach(VideoSubtitlePlacement.allCases) { placement in
                    Text(placementTitle(placement)).tag(placement)
                }
            } label: {
                Text("Placement", comment: "Label for the subtitle placement picker")
            }
            .pickerStyle(.segmented)
            VideoSubtitleSliderRow(
                title: Text("Distance from Edge", comment: "Label for the subtitle distance from the screen edge slider"),
                value: setting(\.edgeDistance),
                range: 8...160,
                step: 1,
                display: { String(format: "%.0f", $0) }
            )
            Toggle(isOn: setting(\.staysAboveControls)) {
                Text("Stay Above Controls", comment: "Toggle that keeps subtitles above the playback controls")
            }
        }
    }

    private var subtitleStylingSection: some View {
        Section(
            header: Text("Subtitle Styling", comment: "Section header for the subtitle styling toggle"),
            footer: Text(
                "Keeps the colors and positions set by the subtitle file. Your font, size, and outline still apply.",
                comment: "Footer explaining that the subtitle styling toggle keeps the subtitle file's own colors and positions"
            )
        ) {
            Toggle(isOn: setting(\.usesSubtitleStyling)) {
                Text("Use Subtitle Styling", comment: "Toggle that applies the subtitle file's own styling")
            }
        }
    }

    private var systemSection: some View {
        Section(
            header: EmptyView(),
            footer: Text(
                "Uses the font, size, and colors from Settings > Accessibility > Subtitles & Captioning.",
                comment: "Footer explaining the use system style toggle"
            )
        ) {
            Toggle(isOn: setting(\.usesSystemDefaults)) {
                Text("Use System Style", comment: "Toggle that uses the system subtitle font and colors")
            }
        }
    }

    private var resetSection: some View {
        Section {
            Button(role: .destructive) {
                appearance = .systemDefault
            } label: {
                Text("Reset to Default", comment: "Button that restores the default subtitle appearance")
                    .frame(maxWidth: .infinity)
            }
        }
    }

    /// Two-way binding for a setting that does not change the look (placement, distance, toggles).
    private func setting<Value>(_ keyPath: WritableKeyPath<VideoSubtitleAppearance, Value>) -> Binding<Value> {
        Binding(
            get: { appearance[keyPath: keyPath] },
            set: { appearance[keyPath: keyPath] = $0 }
        )
    }

    /// Binding for a look setting. Changing it turns off system style so the edit takes effect.
    private func lookBinding<Value>(_ keyPath: WritableKeyPath<VideoSubtitleAppearance, Value>) -> Binding<Value> {
        Binding(
            get: { appearance[keyPath: keyPath] },
            set: { updateLook(keyPath, $0) }
        )
    }

    private func updateLook<Value>(_ keyPath: WritableKeyPath<VideoSubtitleAppearance, Value>, _ value: Value) {
        appearance[keyPath: keyPath] = value
        appearance.usesSystemDefaults = false
    }

    private var edgeChoice: Binding<EdgeChoice> {
        Binding(
            get: { EdgeChoice(textEdgeStyle: appearance.textEdgeStyle) },
            set: { updateLook(\.textEdgeStyle, $0.textEdge) }
        )
    }

    private func weightTitle(_ weight: VideoSubtitleFontWeight) -> String {
        switch weight {
        case .regular:
            return String(localized: "Regular", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitle font weight option for regular text")
        case .medium:
            return String(localized: "Medium", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitle font weight option for medium text")
        case .bold:
            return String(localized: "Bold", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitle font weight option for bold text")
        }
    }

    private func placementTitle(_ placement: VideoSubtitlePlacement) -> String {
        switch placement {
        case .top:
            return String(localized: "Top", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitle placement option at the top of the screen")
        case .bottom:
            return String(localized: "Bottom", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitle placement option at the bottom of the screen")
        }
    }
}

/// Simplified text edge choices shown in the outline and shadow picker.
private enum EdgeChoice: CaseIterable, Identifiable {
    case off
    case shadow
    case outline

    var id: Self { self }

    init(textEdgeStyle: VideoSubtitleTextEdge) {
        switch textEdgeStyle {
        case .none: self = .off
        case .outline: self = .outline
        case .dropShadow, .raised, .depressed, .uniform: self = .shadow
        }
    }

    var textEdge: VideoSubtitleTextEdge {
        switch self {
        case .off: return .none
        case .shadow: return .dropShadow
        case .outline: return .outline
        }
    }

    var title: String {
        switch self {
        case .off:
            return String(localized: "None", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitle text edge option with no outline or shadow")
        case .shadow:
            return String(localized: "Shadow", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitle text edge option with a drop shadow")
        case .outline:
            return String(localized: "Outline", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Subtitle text edge option with an outline")
        }
    }
}
