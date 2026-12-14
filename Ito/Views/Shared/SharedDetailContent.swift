import SwiftUI

public struct SharedDetailContent: View {
    public let isTracked: Bool
    public let tags: [String]?
    public let cleanDescription: String?
    public let onTrackToggle: (() -> Void)?

    @State private var isDescriptionExpanded = false

    public init(isTracked: Bool, tags: [String]?, cleanDescription: String?, onTrackToggle: (() -> Void)? = nil) {
        self.isTracked = isTracked
        self.tags = tags
        self.cleanDescription = cleanDescription
        self.onTrackToggle = onTrackToggle
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            if let onTrackToggle {
                trackingButton(action: onTrackToggle)
                    .padding(.horizontal, 16)
            }

            if let tags = tags, !tags.isEmpty { tagsRow(tags: tags) }
            if let desc = cleanDescription, !desc.isEmpty { descriptionSection(desc) }

            Divider().padding(.horizontal, 16)
        }
        .padding(.bottom, 16)
        .background(Color.clear)
    }

    @ViewBuilder
    private func trackingButton(action: @escaping () -> Void) -> some View {
        if isTracked {
            Button(action: action) {
                Label("Tracking", systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.medium))
            }
            .itoProminentButtonStyle()
        } else {
            Button(action: action) {
                Label("Track", systemImage: "arrow.triangle.2.circlepath")
                    .font(.subheadline.weight(.medium))
            }
            .buttonStyle(.bordered)
            .tint(.primary)
        }
    }

    private func tagsRow(tags: [String]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(tags, id: \.self) { tag in
                    Text(tag).font(.caption).lineLimit(1)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Color(.tertiarySystemFill)).cornerRadius(12)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private func descriptionSection(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(text).font(.subheadline).foregroundStyle(.primary)
                .lineLimit(isDescriptionExpanded ? nil : 3)
                .animation(.easeInOut(duration: 0.2), value: isDescriptionExpanded)

            Button {
                withAnimation(.easeInOut(duration: 0.2)) { isDescriptionExpanded.toggle() }
            } label: {
                Text(isDescriptionExpanded ? "Show less" : "Show more")
                    .font(.caption).fontWeight(.semibold).foregroundStyle(Color.accentColor)
            }
        }
        .padding(.horizontal, 16)
    }
}
