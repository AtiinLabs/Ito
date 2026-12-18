import SwiftUI

/// The language list in a sheet, for the welcome screen's language button.
///
/// Choices rebuild the screen behind the sheet right away. The sheet is attached above that content, so it
/// stays open and its list keeps updating under the person's finger.
struct LanguageSheetView: View {
    @ObservedObject private var controller: AppLanguageController
    private let onDone: () -> Void

    init(controller: AppLanguageController, onDone: @escaping () -> Void) {
        self.controller = controller
        self.onDone = onDone
    }

    var body: some View {
        NavigationView {
            LanguageListView(controller: controller, refresh: .immediately)
                .navigationTitle(Text("Language", comment: "Title of the sheet where the app's language is chosen"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(action: onDone) {
                            Text("Done", comment: "Button that closes the language sheet")
                        }
                        .accessibilityIdentifier("languageSheetDone")
                    }
                }
        }
        .navigationViewStyle(.stack)
        .environment(\.locale, controller.locale)
    }
}
