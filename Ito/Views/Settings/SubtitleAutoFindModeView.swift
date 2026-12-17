import SwiftUI

/// Picks when Ito searches for subtitles on its own. Pure view: the host owns persistence.
struct SubtitleAutoFindModeView: View {
    @Binding var mode: SubtitleAutoFindModePreference

    var body: some View {
        Form {
            Section {
                ForEach(SubtitleAutoFindModePreference.allCases, id: \.self) { option in
                    Button {
                        mode = option
                    } label: {
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: option.settingsTitle)
                                    .foregroundColor(Color(UIColor.label))
                                Text(verbatim: option.settingsDescription)
                                    .font(.footnote)
                                    .foregroundColor(Color(UIColor.secondaryLabel))
                            }
                            Spacer()
                            if option == mode {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(.tint)
                                    .accessibilityHidden(true)
                            }
                        }
                        .frame(minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .accessibilityAddTraits(option == mode ? .isSelected : [])
                    .accessibilityIdentifier("subtitleAutoFind-\(option.rawValue)")
                }
            } footer: {
                Text(
                    "Ito searches the providers that are on when a video opens, using your preferred languages.",
                    comment: "Footer explaining when automatic subtitle search runs"
                )
            }
        }
        .navigationTitle(Text("Automatically Find Subtitles", comment: "Title of the auto-find subtitles mode screen"))
    }
}
