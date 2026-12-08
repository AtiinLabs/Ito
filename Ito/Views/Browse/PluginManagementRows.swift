import Nuke
import NukeUI
import SwiftUI
import ito_runner

extension SystemIcon {
    /// SF Symbol for a plugin-declared icon; unknown icons render nothing rather than a guess.
    var symbolName: String? {
        switch self {
        case .download: return "arrow.down.to.line"
        case .trash: return "trash"
        case .refresh: return "arrow.triangle.2.circlepath"
        case .folder: return "folder"
        case .tray: return "tray"
        case .bookmark: return "bookmark"
        case .stop: return "stop.fill"
        case .play: return "play.fill"
        case .pause: return "pause.fill"
        case .arrowUp: return "arrow.up"
        case .arrowDown: return "arrow.down"
        case .link: return "link"
        case .gear: return "gearshape"
        case .plus: return "plus"
        case .minus: return "minus"
        case .checkmark: return "checkmark"
        case .info: return "info.circle"
        case .unknown: return nil
        }
    }
}

extension Tone {
    var color: Color {
        switch self {
        case .info: return .blue
        case .success: return .green
        case .warning: return .orange
        case .error: return .red
        case .accent: return .accentColor
        case .neutral, .unknown: return .secondary
        }
    }
}

/// Small text badge. The text carries the meaning; color only reinforces it.
struct PluginManagementBadge: View {
    let badge: Badge

    var body: some View {
        Text(verbatim: badge.text)
            .font(.caption.weight(.medium))
            .foregroundColor(badge.tone.color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(badge.tone.color.opacity(0.14), in: Capsule())
    }
}

struct PluginManagementImage: View {
    @Environment(\.sourceCoverRequests) private var coverRequests
    let image: ImageRef?
    let pluginID: String
    var size: CGSize = CGSize(width: 44, height: 44)

    var body: some View {
        switch image {
        case .systemIcon(let icon)?:
            if let name = icon.symbolName {
                Image(systemName: name)
                    .foregroundColor(.accentColor)
                    .frame(width: size.width, height: size.height)
                    .accessibilityHidden(true)
            }
        case .locator(let locator)?:
            if let url = PluginManagementImageLocator.url(pluginID: pluginID, locator: locator) {
                LazyImage(request: coverRequests.request(url, pluginID: pluginID)) { state in
                    if let image = state.image {
                        image.resizable().scaledToFill()
                    } else {
                        Color.secondary.opacity(0.15)
                    }
                }
                .processors([.resize(width: size.width * 2)])
                .frame(width: size.width, height: size.height)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .accessibilityHidden(true)
            } else {
                placeholder
            }
        case .unknown?, nil:
            EmptyView()
        }
    }

    private var placeholder: some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(Color.secondary.opacity(0.15))
            .frame(width: size.width, height: size.height)
            .accessibilityHidden(true)
    }
}

/// Visible, separate Actions control (44 pt). Long press is never the only way to reach an action.
struct PluginManagementActionsMenu: View {
    let actions: [ActionDescriptor]
    let label: String
    let isBusy: Bool
    let run: (ActionDescriptor) -> Void

    var body: some View {
        Menu {
            ForEach(actions, id: \.id) { action in
                Button(role: action.risk == .destructive ? .destructive : nil) {
                    run(action)
                } label: {
                    if let name = action.icon?.symbolName {
                        Label { Text(verbatim: action.title) } icon: { Image(systemName: name) }
                    } else {
                        Text(verbatim: action.title)
                    }
                }
                .disabled(!action.enabled || isBusy)
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.body.weight(.semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text("Actions"))
        .accessibilityValue(Text(verbatim: label))
    }
}

struct PluginManagementRowView: View {
    let row: Row
    let pluginID: String
    let isBusy: Bool
    let canActivate: Bool
    let activate: () -> Void
    let run: (ActionDescriptor) -> Void
    let toggle: (String) -> Void

    private var isDisabled: Bool { row.status == .disabled }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Button(action: activate) {
                HStack(alignment: .center, spacing: 12) {
                    PluginManagementImage(image: row.image, pluginID: pluginID,
                                          size: CGSize(width: 40, height: 56))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: row.title).font(.headline)
                        if let subtitle = row.subtitle {
                            Text(verbatim: subtitle).font(.subheadline).foregroundColor(.secondary)
                        }
                        if let progress = row.progress { progressView(progress) }
                        if let detail = row.detail { detailView(detail) }
                        if !row.badges.isEmpty {
                            HStack(spacing: 6) {
                                ForEach(Array(row.badges.enumerated()), id: \.offset) { _, badge in
                                    PluginManagementBadge(badge: badge)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    accessoryView
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canActivate || isDisabled)
            if !row.actions.isEmpty {
                PluginManagementActionsMenu(actions: row.actions, label: row.title, isBusy: isBusy, run: run)
            }
        }
        .opacity(isDisabled ? 0.55 : 1)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var accessoryView: some View {
        switch row.accessory {
        case .chevron:
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundColor(.secondary)
                .accessibilityHidden(true)
        case .checkmark:
            Image(systemName: "checkmark").foregroundColor(.accentColor)
                .accessibilityLabel(Text("Selected"))
        case .toggle(let on, let actionID):
            Toggle(isOn: Binding(get: { on }, set: { _ in toggle(actionID) })) { Text(verbatim: row.title) }
                .labelsHidden()
                .disabled(isBusy || isDisabled)
        case .none, .unknown:
            EmptyView()
        }
    }

    @ViewBuilder private func progressView(_ progress: ito_runner.Progress) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let value = progress.value {
                ProgressView(value: Double(min(max(value, 0), 1)))
            } else {
                ProgressView().progressViewStyle(.linear)
            }
            if let label = progress.label {
                Text(verbatim: label).font(.caption).foregroundColor(.secondary)
            }
        }
    }

    @ViewBuilder private func detailView(_ detail: String) -> some View {
        switch row.status {
        case .error:
            Label { Text(verbatim: detail) } icon: { Image(systemName: "xmark.circle.fill") }
                .font(.caption).foregroundColor(.red)
        case .warning:
            Label { Text(verbatim: detail) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                .font(.caption).foregroundColor(.orange)
        case .success:
            Label { Text(verbatim: detail) } icon: { Image(systemName: "checkmark.circle.fill") }
                .font(.caption).foregroundColor(.green)
        case .normal, .disabled, .unknown:
            Text(verbatim: detail).font(.caption).foregroundColor(.secondary)
        }
    }
}

/// Grid cell for sections that ask for a grid layout.
struct PluginManagementGridCell: View {
    let row: Row
    let pluginID: String
    let isBusy: Bool
    let canActivate: Bool
    let activate: () -> Void
    let run: (ActionDescriptor) -> Void

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Button(action: activate) {
                VStack(alignment: .leading, spacing: 6) {
                    PluginManagementImage(image: row.image, pluginID: pluginID, size: CGSize(width: 120, height: 170))
                        .frame(maxWidth: .infinity)
                    Text(verbatim: row.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                    if let subtitle = row.subtitle {
                        Text(verbatim: subtitle).font(.caption).foregroundColor(.secondary).lineLimit(2)
                    }
                    if let progress = row.progress?.value {
                        ProgressView(value: Double(min(max(progress, 0), 1)))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canActivate || row.status == .disabled)
            if !row.actions.isEmpty {
                PluginManagementActionsMenu(actions: row.actions, label: row.title, isBusy: isBusy, run: run)
                    .background(.regularMaterial, in: Circle())
            }
        }
        .accessibilityElement(children: .contain)
    }
}
