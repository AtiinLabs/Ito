import SwiftUI

/// Holds the page's structure while its first home response arrives.
struct SourceHomeLoadingView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                VStack(spacing: 16) {
                    RoundedRectangle(cornerRadius: 12)
                        .frame(width: 140, height: 210)
                    RoundedRectangle(cornerRadius: 6)
                        .frame(maxWidth: 280)
                        .frame(height: 22)
                    RoundedRectangle(cornerRadius: 6)
                        .frame(maxWidth: 200)
                        .frame(height: 14)
                    Capsule()
                        .frame(width: 180, height: 44)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
                ForEach(0..<2) { _ in
                    VStack(alignment: .leading, spacing: 14) {
                        RoundedRectangle(cornerRadius: 6)
                            .frame(width: 170, height: 22)
                        HStack(spacing: 12) {
                            ForEach(0..<3) { _ in
                                RoundedRectangle(cornerRadius: 10)
                                    .aspectRatio(2 / 3, contentMode: .fit)
                            }
                        }
                    }
                }
            }
            .foregroundStyle(Color.secondary.opacity(0.12))
            .padding(20)
            .accessibilityHidden(true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Loading source", comment: "VoiceOver announcement while the source home first loads."))
    }
}

struct SourceHomeEmptyView: View {
    let canBrowse: Bool
    let browse: () -> Void
    let search: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "books.vertical")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("Nothing here yet", comment: "Empty source home. The source returned no featured titles or shelves.")
                .font(.title2.bold())
            Text("Search this source to find something to read or watch.", comment: "Instructions shown when a source has no home content.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if canBrowse {
                Button(action: browse) {
                    Text("Browse titles", comment: "Opens this source's unfiltered catalog from an empty home.")
                        .frame(minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
            }
            Button(action: search) {
                Text("Search source", comment: "Opens search within the current source.")
                    .frame(minHeight: 44)
            }
            .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity)
        .padding(32)
    }
}
