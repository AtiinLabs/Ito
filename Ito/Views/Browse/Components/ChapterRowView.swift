import SwiftUI
import ito_runner

public struct ChapterRowView<C: ChapterDisplayable, MenuContent: View>: View {
    let chapter: C
    let isRead: Bool
    let onTap: () -> Void
    /// Marks a text chapter in a series that also has page chapters: it opens in the text reader.
    let marksText: Bool
    /// The chapter's download state. Nil shows nothing, as for a chapter that was never downloaded.
    let downloadState: ChapterDownloadState?
    /// A saved edition the source's current list does not have: it stays readable from this device.
    let isSavedOnly: Bool
    /// The row's place on the series page's reading thread. Nil draws no thread, as for the other callers.
    let thread: ChapterThreadStep?
    /// The language that tells this upload apart from a duplicate of its chapter. Nil when nothing needs telling apart.
    let uploadLanguage: String?
    /// Whether this chapter is bookmarked on this device.
    let isBookmarked: Bool
    /// The menu beside the row and its context menu, built by the caller so it can carry the chapter's download actions. Nil draws neither.
    let menu: MenuContent?
    /// Selection mode: nil outside it, otherwise whether this row is selected. A selecting row has no menu, so a tap only selects.
    let selection: Bool?

    @State private var isPressed = false

    init(
        chapter: C,
        isRead: Bool,
        marksText: Bool = false,
        downloadState: ChapterDownloadState?,
        isSavedOnly: Bool = false,
        thread: ChapterThreadStep? = nil,
        uploadLanguage: String? = nil,
        isBookmarked: Bool = false,
        menu: MenuContent?,
        selection: Bool? = nil,
        onTap: @escaping () -> Void
    ) {
        self.chapter = chapter
        self.isRead = isRead
        self.marksText = marksText
        self.downloadState = downloadState
        self.isSavedOnly = isSavedOnly
        self.thread = thread
        self.uploadLanguage = uploadLanguage
        self.isBookmarked = isBookmarked
        self.menu = menu
        self.selection = selection
        self.onTap = onTap
    }

    public var body: some View {
        HStack(alignment: .center, spacing: 0) {
            Button(action: onTap) {
                HStack(alignment: .center, spacing: 12) {
                    if let selection {
                        Image(systemName: selection ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(selection ? Color.accentColor : Color.secondary)
                            .accessibilityHidden(true)
                    }
                    if let thread {
                        ChapterThreadMark(step: thread)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        chapterTitle
                        chapterSubtitle
                        if isSavedOnly {
                            Text(
                                "Saved only · not in current list",
                                comment: "Caption on a chapter row: this saved copy is not in the source's current chapter list, but it can still be read from this device."
                            )
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if isBookmarked {
                        Image(systemName: "bookmark.fill")
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(Text("Bookmarked", comment: "VoiceOver label for the bookmark mark on a chapter row that is bookmarked on this device."))
                    }
                    trailingIcon
                    if let downloadState {
                        ChapterDownloadIndicator(state: downloadState)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .background(isPressed ? Color(.systemFill) : Color.clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressRecordingButtonStyle(isPressed: $isPressed))
            .disabled(chapter.isPaywalled && selection == nil)
            .accessibilityValue(accessibilityValue)
            .accessibilityAddTraits(selection == true ? .isSelected : [])
            if let menu, selection == nil {
                ChapterRowActionsMenu(menu: menu)
                    .padding(.trailing, 8)
            }
        }
        .modifier(ChapterRowContextMenu(menu: selection == nil ? menu : nil))
    }

    /// The row's spoken value: its thread role first, then the download state where there is one.
    private var accessibilityValue: Text {
        let download = downloadState?.progressValue
        guard let thread else { return download ?? Text(verbatim: "") }
        guard let download else { return Text(thread.role.accessibilityValue) }
        return Text(thread.role.accessibilityValue) + Text(verbatim: ", ") + download
    }

    /// The foreground color for the chapter title, respecting paywalled, read, and default states.
    private var titleColor: Color {
        if chapter.isPaywalled { return .secondary }
        return isRead ? .secondary : .primary
    }

    /// The foreground color for subtitle elements like date and scanlator.
    private var subtitleColor: Color {
        if chapter.isPaywalled { return Color(.tertiaryLabel) }
        return .secondary
    }

    @ViewBuilder
    private var chapterTitle: some View {
        if let title = chapter.title, !title.isEmpty {
            Text(title).font(.subheadline)
                .fontWeight(chapter.isPaywalled ? .regular : (isRead ? .regular : .semibold))
                .foregroundStyle(titleColor)
                .lineLimit(2)
        } else if let num = chapter.chapterNumber {
            let isWhole = num.truncatingRemainder(dividingBy: 1) == 0
            Text("\(chapter is Anime.Episode ? "Episode" : "Chapter") \(isWhole ? String(Int(num)) : String(num))")
                .font(.subheadline)
                .fontWeight(chapter.isPaywalled ? .regular : (isRead ? .regular : .semibold))
                .foregroundStyle(titleColor)
                .lineLimit(1)
        } else {
            Text("\(chapter is Anime.Episode ? "Episode" : "Chapter") —").font(.subheadline).fontWeight(.regular).foregroundStyle(titleColor)
        }
    }

    @ViewBuilder
    private var chapterSubtitle: some View {
        HStack(spacing: 4) {
            if marksText {
                Text("Text")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(subtitleColor)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .overlay(Capsule().stroke(subtitleColor, lineWidth: 0.5))
            }
            if let dateUpload = chapter.dateUpload {
                Text(dateUpload)
                    .font(.caption).foregroundStyle(subtitleColor)
            }
            let scanlator = chapter.scanlator.flatMap { $0.isEmpty ? nil : $0 }
            if let scanlator {
                if chapter.dateUpload != nil {
                    Text("·").font(.caption).foregroundStyle(subtitleColor)
                }
                Text(scanlator)
                    .font(chapter is Anime.Episode ? .caption2.weight(.semibold) : .caption)
                    .foregroundStyle(subtitleColor)
                    .lineLimit(1)
            }
            if let uploadLanguage {
                if chapter.dateUpload != nil || scanlator != nil {
                    Text("·").font(.caption).foregroundStyle(subtitleColor)
                }
                Text(uploadLanguage)
                    .font(.caption).foregroundStyle(subtitleColor)
                    .lineLimit(1)
            }
        }
    }

    @ViewBuilder
    private var trailingIcon: some View {
        if chapter.isPaywalled {
            Image(systemName: "lock.fill")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        } else if isRead {
            Image(systemName: "checkmark.circle.fill").font(chapter is Anime.Episode ? .title3 : .subheadline).foregroundStyle(Color.secondary)
        } else if chapter is Anime.Episode {
             Image(systemName: "play.circle.fill")
                        .font(.title3)
                        .foregroundStyle(Color.accentColor)
        }
    }
}

extension ChapterRowView where MenuContent == EmptyView {
    public init(chapter: C, isRead: Bool, marksText: Bool = false, onTap: @escaping () -> Void) {
        self.init(chapter: chapter, isRead: isRead, marksText: marksText, downloadState: nil, menu: nil, onTap: onTap)
    }
}

/// The per-chapter actions button: a 44-point target beside the row's tap target, so the two never nest.
private struct ChapterRowActionsMenu<MenuContent: View>: View {
    let menu: MenuContent

    var body: some View {
        Menu {
            menu
        } label: {
            Image(systemName: "ellipsis")
                .font(.body.weight(.semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text("Chapter actions", comment: "VoiceOver label for the button that opens actions for one chapter on a series' chapter list."))
    }
}

/// Attaches the row's menu as its context menu only when there is one.
private struct ChapterRowContextMenu<MenuContent: View>: ViewModifier {
    let menu: MenuContent?

    func body(content: Content) -> some View {
        if let menu {
            content.contextMenu { menu }
        } else {
            content
        }
    }
}

/// The reading thread on a row's leading edge: a thread segment above and below a dot whose size and fill follow the role.
private struct ChapterThreadMark: View {
    let step: ChapterThreadStep

    private static let width: CGFloat = 20
    private static let threadWidth: CGFloat = 2

    var body: some View {
        VStack(spacing: 0) {
            segment(isFilled: step.leadingFilled, isShown: step.hasLeadingThread)
            dot
            segment(isFilled: step.trailingFilled, isShown: step.hasTrailingThread)
        }
        .frame(width: Self.width)
        .frame(maxHeight: .infinity)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func segment(isFilled: Bool, isShown: Bool) -> some View {
        if isShown {
            Rectangle()
                .fill(isFilled ? Color.accentColor : Color(.systemGray4))
                .frame(width: Self.threadWidth)
                .frame(maxHeight: .infinity)
        } else {
            Color.clear
                .frame(width: Self.threadWidth)
                .frame(maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var dot: some View {
        switch step.role {
        case .read:
            Circle()
                .fill(Color.accentColor)
                .frame(width: 8, height: 8)
        case .unread:
            Circle()
                .stroke(Color.secondary, lineWidth: 1.5)
                .background(Circle().fill(Color(.systemBackground)))
                .frame(width: 8, height: 8)
        case .upNext:
            Circle()
                .fill(Color.accentColor)
                .frame(width: 14, height: 14)
                .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 2))
        }
    }
}
