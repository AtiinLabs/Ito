import SwiftUI

/// Ordered list of preferred subtitle languages. Pure view: the host owns persistence.
struct SubtitleLanguagePicker: View {
    /// Languages offered in the add sheet, as stored tags parsed once.
    static let commonLanguages: [SubtitleLanguage] = [
        "ja", "en", "zh-Hans", "zh-Hant", "ko", "es", "es-419", "fr", "de", "pt", "pt-BR", "it", "ru", "ar",
        "id", "th", "vi", "ms", "tr", "pl", "nl", "sv", "uk", "he", "hi", "fil"
    ].compactMap(SubtitleLanguage.init(tag:))

    @Binding var languages: [SubtitleLanguage]
    @State private var isAdding = false

    var body: some View {
        List {
            Section {
                ForEach(languages, id: \.self) { language in
                    Text(verbatim: Self.displayName(for: language))
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("subtitleLanguage.row.\(Self.tag(for: language))")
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
                ForEach(Self.commonLanguages, id: \.self) { language in
                    if !languages.contains(language) {
                        Button {
                            languages.append(language)
                            isAdding = false
                        } label: {
                            Text(verbatim: Self.displayName(for: language))
                                .foregroundStyle(.primary)
                                .frame(minHeight: 44)
                        }
                        .accessibilityIdentifier("subtitleLanguage.option.\(Self.tag(for: language))")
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

    /// Stored form of a language, e.g. "ja", "zh-Hans", "pt-BR", "es-419".
    static func tag(for language: SubtitleLanguage) -> String {
        [language.code, language.script, language.region].compactMap { $0 }.joined(separator: "-")
    }

    /// Localized language name from the system locale. Falls back to the base language name with the script.
    static func displayName(for language: SubtitleLanguage, locale: Locale = .current) -> String {
        let identifier = [language.code, language.script, language.region].compactMap { $0 }.joined(separator: "_")
        if let name = locale.localizedString(forIdentifier: identifier) {
            return name
        }
        let base = locale.localizedString(forLanguageCode: language.code) ?? language.code.uppercased()
        guard let script = language.script else { return base }
        return "\(base) (\(script))"
    }
}
