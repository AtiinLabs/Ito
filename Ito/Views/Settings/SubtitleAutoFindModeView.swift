import SwiftUI

/// Chooses when Ito searches for subtitles without being asked.
struct SubtitleAutoFindModeView: View {
    @Binding var mode: SubtitleAutoFindModePreference

    var body: some View {
        Form {
            Section {
                ForEach(SubtitleAutoFindModePreference.allCases, id: \.self) { option in
                    Button {
                        mode = option
                    } label: {
                        HStack {
                            Text(option.settingsTitle)
                                .foregroundColor(.primary)
                            Spacer()
                            if option == mode {
                                Image(systemName: "checkmark")
                                    .accessibilityHidden(true)
                            }
                        }
                        .frame(minHeight: 44)
                    }
                    .accessibilityAddTraits(option == mode ? .isSelected : [])
                    .accessibilityIdentifier("subtitleAutoFind-\(option.rawValue)")
                }
            } footer: {
                Text(
                    "Ito searches your configured providers when a video opens, using your preferred languages.",
                    comment: "Footer explaining automatic subtitle search modes"
                )
            }
        }
        .navigationTitle(String(localized: "Automatically Find Subtitles", comment: "Navigation title for the auto-find subtitles mode picker"))
    }
}
