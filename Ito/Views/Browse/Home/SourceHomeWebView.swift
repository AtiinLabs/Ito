import Foundation
import SafariServices
import SwiftUI

/// Only web URLs reach Safari; source-supplied custom schemes are never executed.
struct SourceHomeWebPage: Identifiable {
    let id = UUID()
    let url: URL

    init?(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty else { return nil }
        self.url = url
    }
}

/// Presented modally, separate from the plugin's private sign-in web session.
struct SourceHomeWebView: UIViewControllerRepresentable {
    let page: SourceHomeWebPage

    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: page.url)
    }

    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}
