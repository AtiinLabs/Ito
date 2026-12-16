import SwiftUI

public struct SharedDetailContent: View {
    public let tags: [String]?
    public let cleanDescription: String?

    @State private var isDescriptionExpanded = false

    public init(tags: [String]?, cleanDescription: String?) {
        self.tags = tags
        self.cleanDescription = cleanDescription
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            if let tags = tags, !tags.isEmpty { tagsRow(tags: tags) }
            if let desc = cleanDescription, !desc.isEmpty { descriptionSection(desc) }

            Divider().padding(.horizontal, 16)
        }
        .padding(.bottom, 16)
        .background(Color.clear)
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
