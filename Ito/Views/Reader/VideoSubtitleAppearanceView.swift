import SwiftUI
import UIKit

struct VideoSubtitleAppearanceView: View {
    @Binding var appearance: VideoSubtitleAppearance

    var body: some View {
            Form {
                Section {
                    preview
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 18)
                        .listRowInsets(EdgeInsets())
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(Text("Subtitle preview", comment: "VoiceOver label for the sample subtitle shown in subtitle appearance settings."))
                } header: {
                    Text("Preview", comment: "Subtitle appearance settings section containing a live sample.")
                }

                Section {
                    Toggle(isOn: $appearance.usesSystemDefaults) {
                        Text("Use System Defaults", comment: "Keep subtitle appearance linked to the device's Subtitles & Captioning preferences.")
                    }

                    if !appearance.usesSystemDefaults {
                        Picker(selection: setting(\.fontFamily)) {
                            ForEach(VideoSubtitleFontFamily.allCases) { family in
                                Text(family.title).tag(family)
                            }
                        } label: {
                            Text("Font Family", comment: "Subtitle appearance setting for the typeface family.")
                        }

                        Slider(value: setting(\.fontSize), in: 12...48, step: 1) {
                            Text("Font Size", comment: "Subtitle appearance setting for the font size.")
                        } minimumValueLabel: {
                            Text(12.formatted())
                        } maximumValueLabel: {
                            Text(48.formatted())
                        }
                        .accessibilityValue(Text(appearance.fontSize.formatted()))
                        .accessibilityIdentifier("videoSubtitleFontSize")

                        colorPicker("Text Color", comment: "Subtitle appearance setting for subtitle text color.", keyPath: \.textColor)
                        opacitySlider("Text Opacity", comment: "Subtitle appearance setting for subtitle text transparency.", keyPath: \.textOpacity)
                        colorPicker("Background Color", comment: "Subtitle appearance setting for the text background color.", keyPath: \.backgroundColor)
                        opacitySlider("Background Opacity", comment: "Subtitle appearance setting for the text background transparency.", keyPath: \.backgroundOpacity)
                        colorPicker("Window Color", comment: "Subtitle appearance setting for the window surrounding the subtitle background.", keyPath: \.windowColor)
                        opacitySlider("Window Opacity", comment: "Subtitle appearance setting for the subtitle window transparency.", keyPath: \.windowOpacity)

                        Picker(selection: setting(\.textEdgeStyle)) {
                            ForEach(VideoSubtitleTextEdge.allCases) { edge in
                                Text(edge.title).tag(edge)
                            }
                        } label: {
                            Text("Text Edge", comment: "Subtitle appearance setting for the outline or shadow around subtitle text.")
                        }

                        Slider(value: setting(\.bottomPlacement), in: 16...160, step: 4) {
                            Text("Bottom Placement", comment: "Subtitle appearance setting for the vertical distance from the bottom edge.")
                        } minimumValueLabel: {
                            Text(16.formatted())
                        } maximumValueLabel: {
                            Text(160.formatted())
                        }
                        .accessibilityValue(Text(appearance.bottomPlacement.formatted()))
                    }
                } header: {
                    Text("Appearance", comment: "Subtitle appearance settings section.")
                } footer: {
                    Text("Font size follows the device's Dynamic Type setting.", comment: "Explains that customized subtitle font sizes scale with the system accessibility text size.")
                }

                Section {
                    Button(role: .destructive) {
                        appearance = .systemDefault
                    } label: {
                        Text("Reset to System Defaults", comment: "Reset all custom subtitle appearance settings and restore the device settings.")
                    }
                    .disabled(appearance.usesSystemDefaults)
                }
            }
            .navigationTitle(Text("Subtitle Appearance", comment: "Title of the sheet for customizing soft subtitle appearance."))
    }

    private var preview: some View {
        let style = VideoSubtitleStyle.current().applying(appearance)
        let edge = style.edgeShadow
        return Text("Sample subtitle", comment: "Example subtitle text in the live appearance preview.")
            .font(Font(style.font))
            .foregroundColor(style.foregroundColor)
            .multilineTextAlignment(.center)
            .shadow(color: edge?.color ?? .clear, radius: edge?.radius ?? 0, x: edge?.x ?? 0, y: edge?.y ?? 0)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(style.backgroundColor)
            .cornerRadius(style.windowCornerRadius)
            .padding(4)
            .background(style.windowColor)
            .cornerRadius(style.windowCornerRadius)
            .padding(.bottom, style.bottomPlacement)
    }

    private func setting<Value>(_ keyPath: WritableKeyPath<VideoSubtitleAppearance, Value>) -> Binding<Value> {
        Binding(
            get: { appearance[keyPath: keyPath] },
            set: { value in
                appearance[keyPath: keyPath] = value
                appearance.usesSystemDefaults = false
            }
        )
    }

    private func colorPicker(
        _ title: LocalizedStringKey,
        comment: StaticString,
        keyPath: WritableKeyPath<VideoSubtitleAppearance, VideoSubtitleColor>
    ) -> some View {
        ColorPicker(selection: Binding(
            get: { appearance[keyPath: keyPath].color },
            set: { color in
                var red: CGFloat = 0
                var green: CGFloat = 0
                var blue: CGFloat = 0
                UIColor(color).getRed(&red, green: &green, blue: &blue, alpha: nil)
                appearance[keyPath: keyPath] = VideoSubtitleColor(
                    red: Double(red),
                    green: Double(green),
                    blue: Double(blue)
                )
                appearance.usesSystemDefaults = false
            }
        ), supportsOpacity: false) {
            Text(title, comment: comment)
        }
    }

    private func opacitySlider(
        _ title: LocalizedStringKey,
        comment: StaticString,
        keyPath: WritableKeyPath<VideoSubtitleAppearance, Double>
    ) -> some View {
        Slider(value: setting(keyPath), in: 0...1, step: 0.05) {
            Text(title, comment: comment)
        } minimumValueLabel: {
            Text(0.0.formatted(.percent))
        } maximumValueLabel: {
            Text(1.0.formatted(.percent))
        }
        .accessibilityValue(Text(appearance[keyPath: keyPath].formatted(.percent)))
    }
}
