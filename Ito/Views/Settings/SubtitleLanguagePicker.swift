import SwiftUI

/// Ordered list of preferred subtitle languages. Pure view: the host owns persistence.
struct SubtitleLanguagePicker: View {
    static let commonLanguageCodes: [String] = ["ja", "en", "zh", "ko", "es", "fr", "de", "pt", "it", "ru", "ar"]

    @Binding var languages: [SubtitleLanguage]
    @State private var isAdding = false

    var body: some View {
        List {
            Section {
                ForEach(languages, id: \.self) { language in
                    Text(verbatim: Self.displayName(for: language))
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("subtitleLanguage.row.\(language.code)")
                }
                .onMove { source, destination in
                    languages.move(fromOffsets: source, toOffset: destination)
                }
                .onDelete { offsets in
                    languages.remove(atOffsets: offsets)
                }
            } footer: {
                Text("Earlier languages are tried first when Ito chooses a subtitle.", comment: "Footer explaining that the language order sets search priority")
            }

            Section {
                Button {
                    isAdding = true
                } label: {
                    Text("Add Language", comment: "Button that opens the list of languages to add to preferences")
                        .frame(minHeight: 44)
                }
                .accessibilityIdentifier("subtitleLanguage.add")
            }
        }
        .navigationTitle(Text("Preferred Languages", comment: "Title of the preferred subtitle languages list"))
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                EditButton()
            }
        }
        .sheet(isPresented: $isAdding) {
            addSheet
        }
    }

    private var addSheet: some View {
        NavigationView {
            List {
                ForEach(Self.commonLanguageCodes, id: \.self) { code in
                    let language = SubtitleLanguage(code: code)
                    if !languages.contains(where: { $0.matches(language) }) {
                        Button {
                            languages.append(language)
                            isAdding = false
                        } label: {
                            Text(verbatim: Self.displayName(for: language))
                                .foregroundStyle(.primary)
                                .frame(minHeight: 44)
                        }
                        .accessibilityIdentifier("subtitleLanguage.option.\(code)")
                    }
                }
            }
            .navigationTitle(Text("Add Language", comment: "Title of the sheet that lists languages to add"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        isAdding = false
                    } label: {
                        Text("Cancel", comment: "Button that dismisses the add language sheet")
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    /// Localized language name from the system locale, falling back to the uppercased code.
    static func displayName(for language: SubtitleLanguage, locale: Locale = .current) -> String {
        let base = locale.localizedString(forLanguageCode: language.code) ?? language.code.uppercased()
        guard let script = language.script else { return base }
        return "\(base) (\(script))"
    }
}
