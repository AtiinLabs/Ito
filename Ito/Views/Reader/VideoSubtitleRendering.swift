import SwiftUI
import UIKit

/// Builds the styled subtitle text shared by the on-screen overlay and the Picture-in-Picture burn-in.
nonisolated enum VideoSubtitleAttributedText {
    static func make(runs: [VTTRun], style: VideoSubtitleStyle, pointSize: CGFloat) -> NSAttributedString {
        let text = NSMutableAttributedString()
        for run in runs where !run.text.isEmpty {
            let attributes = attributes(for: run, style: style, pointSize: pointSize)
            text.append(NSAttributedString(string: run.text, attributes: attributes))
        }
        return text
    }

    /// Stroke-only copy of `text` drawn underneath it, so the outline grows outward instead of eating the glyph fill.
    /// Nil unless the style uses an outline. The stroke is centred on the glyph path, hence twice the visible width.
    static func outlinePass(of text: NSAttributedString, style: VideoSubtitleStyle) -> NSAttributedString? {
        guard style.textEdgeStyle == .outline, text.length > 0 else { return nil }
        let outline = NSMutableAttributedString(attributedString: text)
        let range = NSRange(location: 0, length: outline.length)
        outline.removeAttribute(.backgroundColor, range: range)
        outline.removeAttribute(.shadow, range: range)
        outline.addAttributes([
            .foregroundColor: style.uiEdgeColor,
            .strokeColor: style.uiEdgeColor,
            // A percentage of the font size, so a rescaled rendering (Picture in Picture) keeps the proportion.
            .strokeWidth: NSNumber(value: Double(2 * style.outlineWidth / max(style.pointSize, 1) * 100))
        ], range: range)
        return outline
    }

    private static func attributes(for run: VTTRun, style: VideoSubtitleStyle, pointSize: CGFloat) -> [NSAttributedString.Key: Any] {
        var attributes: [NSAttributedString.Key: Any] = [
            .font: style.font(pointSize: pointSize, italic: run.isItalic, bold: run.isBold),
            .foregroundColor: textColor(for: run, style: style)
        ]
        if run.isUnderlined {
            attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }
        if style.usesSubtitleStyling, let background = run.backgroundColor {
            attributes[.backgroundColor] = VideoSubtitleRGBA(background).uiColor
        }
        if let shadow = edgeShadow(style: style, pointSize: pointSize) {
            attributes[.shadow] = shadow
        }
        return attributes
    }

    /// Author colour wins only when the user allows subtitle styling and it stays readable on the box behind it.
    private static func textColor(for run: VTTRun, style: VideoSubtitleStyle) -> UIColor {
        guard style.usesSubtitleStyling, let author = run.color else { return style.uiTextColor }
        let authorColor = VideoSubtitleRGBA(author)
        let backdrop = backdrop(for: run, style: style)
        return authorColor.contrastRatio(with: backdrop) >= minimumReadableContrast ? authorColor.uiColor : style.uiTextColor
    }

    /// Composites the window and background behind the text, assuming a dark picture behind transparent boxes.
    private static func backdrop(for run: VTTRun, style: VideoSubtitleStyle) -> VideoSubtitleRGBA {
        var result = VideoSubtitleRGBA.black
        result = VideoSubtitleRGBA(style.uiWindowColor).over(result)
        result = VideoSubtitleRGBA(style.uiBackgroundColor).over(result)
        if style.usesSubtitleStyling, let background = run.backgroundColor {
            result = VideoSubtitleRGBA(background).over(result)
        }
        return result
    }

    private static func edgeShadow(style: VideoSubtitleStyle, pointSize: CGFloat) -> NSShadow? {
        let unit = max(1, pointSize / 18)
        let offset: CGSize
        let blur: CGFloat
        switch style.textEdgeStyle {
        case .dropShadow:
            offset = CGSize(width: unit, height: unit)
            blur = 2 * unit
        case .raised:
            offset = CGSize(width: 0, height: unit)
            blur = 0
        case .depressed:
            offset = CGSize(width: 0, height: -unit)
            blur = 0
        case .uniform:
            offset = .zero
            blur = 2 * unit
        case .none, .outline:
            return nil
        }
        let shadow = NSShadow()
        shadow.shadowColor = style.uiEdgeColor
        shadow.shadowOffset = offset
        shadow.shadowBlurRadius = blur
        return shadow
    }

    /// WCAG AA threshold for large text, the lowest contrast an author colour may have and still be used.
    private static let minimumReadableContrast: CGFloat = 3
}

/// Where one active cue is drawn: on a screen edge, or at the author's anchor.
nonisolated enum VideoSubtitleCueSlot: Equatable {
    case edge(VideoSubtitlePlacement)
    case anchored(VTTCueAnchor)

    init(cue: VTTCue, style: VideoSubtitleStyle) {
        guard style.usesSubtitleStyling else {
            self = .edge(style.placement)
            return
        }
        if let anchor = cue.anchor, anchor.line != nil {
            self = .anchored(anchor)
        } else {
            self = .edge(cue.placement == .top ? .top : style.placement)
        }
    }

    /// Edge used when a slot must be drawn without anchor geometry, such as the Picture-in-Picture rasterizer.
    var edge: VideoSubtitlePlacement {
        switch self {
        case let .edge(placement):
            placement
        case let .anchored(anchor):
            (anchor.line ?? 100) < 50 ? .top : .bottom
        }
    }
}

/// Layout constants shared by the overlay views.
nonisolated enum VideoSubtitleOverlayMetrics {
    static let sideMargin: CGFloat = 16
    static let windowInset: CGFloat = 4
    static let textInsetX: CGFloat = 16
    static let textInsetY: CGFloat = 8
    static let spacing: CGFloat = 4
    /// Height of the bottom transport bar (44 pt timeline, the time labels and its padding) plus a small gap. A bottom
    /// cue is lifted above it while controls are visible; overstating it pushed cues into the middle of short
    /// landscape screens.
    static let transportHeight: CGFloat = 80
    /// Height of the top controls (44 pt buttons below a 4 pt inset) plus a small gap. A top cue is lowered below it.
    static let topControlsHeight: CGFloat = 56
}

/// Subtitle cues drawn with UIKit labels in rounded window and background boxes over the video.
struct VideoSubtitleOverlay: UIViewRepresentable {
    let cues: [VTTCue]
    let style: VideoSubtitleStyle
    let controlsVisible: Bool
    /// Distance from the bottom edge that bottom cues must stay above, such as a visible Skip Intro button.
    var bottomClearance: CGFloat = 0
    /// The video picture in view coordinates. Drawings are placed on it, and anchored cues are positioned against it.
    var videoRect: CGRect?

    func makeUIView(context: Context) -> VideoSubtitleOverlayView {
        VideoSubtitleOverlayView()
    }

    func updateUIView(_ view: VideoSubtitleOverlayView, context: Context) {
        view.update(cues: cues, style: style, controlsVisible: controlsVisible, bottomClearance: bottomClearance, videoRect: videoRect)
    }
}

final class VideoSubtitleOverlayView: UIView {
    private var boxes: [VideoSubtitleBoxView] = []
    private var style: VideoSubtitleStyle?
    private var controlsVisible = false
    private var bottomClearance: CGFloat = 0
    /// Hosts the drawing layers. Added before any text box, so it sits beneath them.
    private let drawingHost = CALayer()
    private var drawingLayers: [VideoSubtitleDrawingLayers] = []
    private var drawings: [SubtitleDrawing] = []
    private var videoRect: CGRect?

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        layer.addSublayer(drawingHost)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    func update(cues: [VTTCue], style: VideoSubtitleStyle, controlsVisible: Bool, bottomClearance: CGFloat = 0, videoRect: CGRect? = nil) {
        let visible = cues.filter { $0.runs.contains { !$0.text.isEmpty } }
        while boxes.count > visible.count {
            boxes.removeLast().removeFromSuperview()
        }
        while boxes.count < visible.count {
            let box = VideoSubtitleBoxView()
            addSubview(box)
            boxes.append(box)
        }
        for (box, cue) in zip(boxes, visible) {
            box.configure(runs: cue.runs, style: style, slot: VideoSubtitleCueSlot(cue: cue, style: style))
        }
        updateDrawings(cues.compactMap(\.drawing))
        self.style = style
        self.controlsVisible = controlsVisible
        self.bottomClearance = bottomClearance
        self.videoRect = videoRect
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutDrawings()
        guard let style else { return }
        let area = bounds.inset(by: safeAreaInsets)
        let maxWidth = max(0, area.width - 2 * VideoSubtitleOverlayMetrics.sideMargin)
        let lift = style.staysAboveControls && controlsVisible
        let topOffset = style.edgeDistance + (lift ? VideoSubtitleOverlayMetrics.topControlsHeight : 0)
        let bottomOffset = max(
            style.edgeDistance + (lift ? VideoSubtitleOverlayMetrics.transportHeight : 0),
            bottomClearance
        )

        var topStack: [VideoSubtitleBoxView] = []
        var bottomStack: [VideoSubtitleBoxView] = []
        var anchored: [VideoSubtitleBoxView] = []
        for box in boxes {
            switch box.slot {
            case let .anchored(anchor):
                placeAnchored(box, anchor: anchor, picture: videoRect ?? area, area: area, maxWidth: maxWidth)
                anchored.append(box)
            case .edge(.top):
                topStack.append(box)
            case .edge(.bottom):
                bottomStack.append(box)
            }
        }
        stack(topStack, in: area, maxWidth: maxWidth, fromTop: true, offset: topOffset)
        stack(bottomStack, in: area, maxWidth: maxWidth, fromTop: false, offset: bottomOffset)
        let stacked = (topStack + bottomStack).map(\.frame)
        for box in anchored {
            box.frame = Self.clear(box.frame, of: stacked, in: area)
        }
    }

    /// Moves an anchored cue off the stacked edge cues: up in the lower half, down in the upper half.
    private static func clear(_ frame: CGRect, of obstacles: [CGRect], in area: CGRect) -> CGRect {
        var result = frame
        let movesUp = frame.midY > area.midY
        let ordered = obstacles.sorted { movesUp ? $0.minY > $1.minY : $0.minY < $1.minY }
        for obstacle in ordered where result.intersects(obstacle) {
            result.origin.y = movesUp
                ? obstacle.minY - VideoSubtitleOverlayMetrics.spacing - result.height
                : obstacle.maxY + VideoSubtitleOverlayMetrics.spacing
        }
        result.origin.y = min(max(result.origin.y, area.minY), area.maxY - result.height)
        return result
    }

    private func stack(
        _ stack: [VideoSubtitleBoxView],
        in area: CGRect,
        maxWidth: CGFloat,
        fromTop: Bool,
        offset: CGFloat
    ) {
        let sizes = stack.map { $0.fittedSize(maxWidth: maxWidth) }
        let spacing = VideoSubtitleOverlayMetrics.spacing
        let total = sizes.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(0, sizes.count - 1))
        var y = fromTop ? area.minY + offset : area.maxY - offset - total
        for (box, size) in zip(stack, sizes) {
            box.frame = CGRect(x: area.midX - size.width / 2, y: y, width: size.width, height: size.height)
            y += size.height + spacing
        }
    }

    private func placeAnchored(_ box: VideoSubtitleBoxView, anchor: VTTCueAnchor, picture: CGRect, area: CGRect, maxWidth: CGFloat) {
        let anchoredWidth = anchor.size.map { min(maxWidth, CGFloat($0) / 100 * picture.width) } ?? maxWidth
        let size = box.fittedSize(maxWidth: anchoredWidth)
        var left = picture.midX - size.width / 2
        if let position = anchor.position {
            let x = picture.minX + CGFloat(position) / 100 * picture.width
            switch anchor.align {
            case .start: left = x
            case .center: left = x - size.width / 2
            case .end: left = x - size.width
            }
        }
        left = min(max(left, area.minX), area.maxX - size.width)
        let line = picture.minY + CGFloat(anchor.line ?? 0) / 100 * picture.height
        let top = min(max(line, area.minY), area.maxY - size.height)
        box.frame = CGRect(x: left, y: top, width: size.width, height: size.height)
    }

    private func updateDrawings(_ drawings: [SubtitleDrawing]) {
        while drawingLayers.count > drawings.count {
            drawingLayers.removeLast().all.forEach { $0.removeFromSuperlayer() }
        }
        while drawingLayers.count < drawings.count {
            let layers = VideoSubtitleDrawingLayers()
            layers.all.forEach { drawingHost.addSublayer($0) }
            drawingLayers.append(layers)
        }
        self.drawings = drawings
    }

    /// Places every drawing on the video picture. Without a picture, or where a drawing has no commands, its layers are hidden.
    private func layoutDrawings() {
        drawingHost.frame = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let picture = videoRect ?? .zero
        for (layers, drawing) in zip(drawingLayers, drawings) {
            let path = videoRect.flatMap { drawing.path(in: $0) }
            let offset = drawing.shadowOffset(in: picture)
            layers.shadow.path = path
            layers.shadow.setAffineTransform(CGAffineTransform(translationX: offset, y: offset))
            layers.shadow.fillColor = drawing.shadow?.cgColor
            layers.shadow.isHidden = path == nil || drawing.shadow == nil
            layers.outline.path = path
            layers.outline.lineWidth = 2 * drawing.outlineWidth(in: picture)
            layers.outline.strokeColor = drawing.outline?.cgColor
            layers.outline.isHidden = path == nil || drawing.outline == nil
            layers.fill.path = path
            layers.fill.fillColor = drawing.fill?.cgColor
            layers.fill.isHidden = path == nil || drawing.fill == nil
        }
        CATransaction.commit()
    }
}

/// The three layers that draw one `\p` drawing, bottom to top: edge shadow, outline, fill.
private struct VideoSubtitleDrawingLayers {
    let shadow = CAShapeLayer()
    let outline = CAShapeLayer()
    let fill = CAShapeLayer()

    init() {
        outline.fillColor = nil
        outline.lineJoin = .round
    }

    var all: [CAShapeLayer] { [shadow, outline, fill] }
}

/// One cue: a window box holding a background box that holds the centered, wrapped label. An outline label with
/// identical layout sits under the text label, so the stroke never covers the glyph fill.
private final class VideoSubtitleBoxView: UIView {
    private let fillView = UIView()
    private let outlineLabel = UILabel()
    private let label = UILabel()
    private(set) var slot: VideoSubtitleCueSlot = .edge(.bottom)

    init() {
        super.init(frame: .zero)
        addSubview(fillView)
        for textLabel in [outlineLabel, label] {
            fillView.addSubview(textLabel)
            textLabel.numberOfLines = 0
            textLabel.lineBreakMode = .byWordWrapping
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    func configure(runs: [VTTRun], style: VideoSubtitleStyle, slot: VideoSubtitleCueSlot) {
        self.slot = slot
        backgroundColor = style.uiWindowColor
        layer.cornerRadius = style.cornerRadius
        fillView.backgroundColor = style.uiBackgroundColor
        fillView.layer.cornerRadius = style.cornerRadius
        let text = VideoSubtitleAttributedText.make(runs: runs, style: style, pointSize: style.pointSize)
        label.attributedText = text
        label.textAlignment = alignment(for: slot)
        let outline = VideoSubtitleAttributedText.outlinePass(of: text, style: style)
        outlineLabel.attributedText = outline
        outlineLabel.textAlignment = label.textAlignment
        outlineLabel.isHidden = outline == nil
    }

    func fittedSize(maxWidth: CGFloat) -> CGSize {
        let insetX = VideoSubtitleOverlayMetrics.windowInset + VideoSubtitleOverlayMetrics.textInsetX
        let insetY = VideoSubtitleOverlayMetrics.windowInset + VideoSubtitleOverlayMetrics.textInsetY
        let textWidth = max(0, maxWidth - 2 * insetX)
        let text = label.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude))
        return CGSize(width: ceil(text.width) + 2 * insetX, height: ceil(text.height) + 2 * insetY)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        fillView.frame = bounds.insetBy(dx: VideoSubtitleOverlayMetrics.windowInset, dy: VideoSubtitleOverlayMetrics.windowInset)
        label.frame = fillView.bounds.insetBy(dx: VideoSubtitleOverlayMetrics.textInsetX, dy: VideoSubtitleOverlayMetrics.textInsetY)
        outlineLabel.frame = label.frame
    }

    private func alignment(for slot: VideoSubtitleCueSlot) -> NSTextAlignment {
        guard case let .anchored(anchor) = slot else { return .center }
        switch anchor.align {
        case .start: return .left
        case .center: return .center
        case .end: return .right
        }
    }
}

/// sRGB colour with straight alpha, used for author contrast checks and compositing.
nonisolated struct VideoSubtitleRGBA: Equatable {
    let red: CGFloat
    let green: CGFloat
    let blue: CGFloat
    let alpha: CGFloat

    static let black = VideoSubtitleRGBA(red: 0, green: 0, blue: 0, alpha: 1)

    init(red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    init(_ color: VTTColor) {
        self.init(red: CGFloat(color.red), green: CGFloat(color.green), blue: CGFloat(color.blue), alpha: CGFloat(color.alpha))
    }

    init(_ color: UIColor) {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        self.init(red: red, green: green, blue: blue, alpha: alpha)
    }

    var uiColor: UIColor {
        UIColor(red: red, green: green, blue: blue, alpha: alpha)
    }

    /// Source-over compositing: `self` drawn on top of `backdrop`.
    func over(_ backdrop: VideoSubtitleRGBA) -> VideoSubtitleRGBA {
        let outAlpha = alpha + backdrop.alpha * (1 - alpha)
        guard outAlpha > 0 else { return backdrop }
        let backdropWeight = backdrop.alpha * (1 - alpha)
        func channel(_ top: CGFloat, _ bottom: CGFloat) -> CGFloat {
            (top * alpha + bottom * backdropWeight) / outAlpha
        }
        return VideoSubtitleRGBA(
            red: channel(red, backdrop.red),
            green: channel(green, backdrop.green),
            blue: channel(blue, backdrop.blue),
            alpha: outAlpha
        )
    }

    /// WCAG contrast ratio between the luminances of two opaque colours.
    func contrastRatio(with other: VideoSubtitleRGBA) -> CGFloat {
        let first = relativeLuminance
        let second = other.relativeLuminance
        return (max(first, second) + 0.05) / (min(first, second) + 0.05)
    }

    private var relativeLuminance: CGFloat {
        0.2126 * Self.linear(red) + 0.7152 * Self.linear(green) + 0.0722 * Self.linear(blue)
    }

    private static func linear(_ channel: CGFloat) -> CGFloat {
        channel <= 0.03928 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
    }
}

extension SubtitleRGBA {
    /// sRGB colour for the overlay layers and the Picture-in-Picture rasterizer.
    nonisolated var cgColor: CGColor {
        CGColor(srgbRed: CGFloat(red), green: CGFloat(green), blue: CGFloat(blue), alpha: CGFloat(alpha))
    }
}
