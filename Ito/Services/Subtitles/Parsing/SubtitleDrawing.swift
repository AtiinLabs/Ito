import CoreGraphics

nonisolated struct SubtitleRGBA: Hashable, Sendable {
    let red: Double
    let green: Double
    let blue: Double
    /// 0...1, where 1 is opaque.
    let alpha: Double
}

/// A vector drawing from an ASS `\p` drawing-mode dialogue.
///
/// Geometry is stored in drawing units already divided by `2^(level-1)`. `localPath` applies
/// `scale` (`\fscx`/`\fscy`) and is unpositioned. `transform(into:)` is meant to be applied to
/// `localPath` and does not scale again; `path(in:)` does exactly that.
nonisolated struct SubtitleDrawing: Hashable, Sendable {
    nonisolated enum Command: Hashable, Sendable {
        /// `m`, and `n` (move without closing).
        case move(CGPoint)
        /// `l`, one per point.
        case line(CGPoint)
        /// `b`: control1, control2, end.
        case cubic(CGPoint, CGPoint, CGPoint)
        /// Implicit before each `m` after the first, and at the end of the shape.
        case close
    }

    /// Style margins in PlayRes units, used when `position` is nil.
    nonisolated struct Margins: Hashable, Sendable {
        let left: CGFloat
        let right: CGFloat
        let vertical: CGFloat
    }

    let commands: [Command]
    /// Script PlayResX/Y; 384x288 when both are absent, a missing one is derived 4:3 from the other.
    let playResolution: CGSize
    /// `\pos` or `\move` start, in PlayRes units. nil places the drawing by alignment and `margins`.
    let position: CGPoint?
    /// Numpad alignment 1...9.
    let alignment: Int
    let margins: Margins
    /// `\fscx/\fscy` ÷ 100, default 1.
    let scale: CGSize
    /// `\frz`, counter-clockwise in the ASS convention, default 0.
    let rotationDegrees: Double
    /// `\org` in PlayRes units. nil uses the position/anchor point.
    let rotationOrigin: CGPoint?
    /// `\pbo` in drawing units; positive moves down. Default 0.
    let baselineOffset: Double
    /// `\1c` with `\1a`/`\alpha`. nil when fully transparent.
    let fill: SubtitleRGBA?
    /// `\3c` with `\3a`. nil when transparent or `outlineWidth` is 0.
    let outline: SubtitleRGBA?
    /// `\bord` in PlayRes px (style Outline default).
    let outlineWidth: Double
    /// `\4c` with `\4a`. nil when transparent or `shadowOffset` is 0.
    let shadow: SubtitleRGBA?
    /// `\shad` in PlayRes px (style Shadow default).
    let shadowOffset: Double

    /// The local path (after `scale`), unpositioned.
    var localPath: CGPath {
        let path = CGMutablePath()
        for command in commands {
            switch command {
            case .move(let point):
                path.move(to: scaled(point))
            case .line(let point):
                path.addLine(to: scaled(point))
            case .cubic(let control1, let control2, let end):
                path.addCurve(to: scaled(end), control1: scaled(control1), control2: scaled(control2))
            case .close:
                path.closeSubpath()
            }
        }
        return path
    }

    /// The transform from `localPath` to a target rect that shows the PlayRes frame.
    func transform(into rect: CGRect) -> CGAffineTransform {
        transform(into: rect, bounds: localPath.boundingBoxOfPath)
    }

    /// `localPath` transformed into `rect`, or nil when there are no commands.
    func path(in rect: CGRect) -> CGPath? {
        guard !commands.isEmpty else { return nil }
        let local = localPath
        var affine = transform(into: rect, bounds: local.boundingBoxOfPath)
        return local.copy(using: &affine)
    }

    /// Outline width in rect points.
    func outlineWidth(in rect: CGRect) -> CGFloat {
        CGFloat(outlineWidth) * rect.height / playResolution.height
    }

    /// Shadow offset in rect points.
    func shadowOffset(in rect: CGRect) -> CGFloat {
        CGFloat(shadowOffset) * rect.height / playResolution.height
    }

    private func scaled(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x * scale.width, y: point.y * scale.height)
    }

    /// Applies alignment and `\pbo` in PlayRes space, rotates around the origin, then maps PlayRes to `rect`.
    private func transform(into rect: CGRect, bounds: CGRect) -> CGAffineTransform {
        let anchor = anchorPoint
        let localAnchor = localAnchorPoint(in: bounds)
        let origin = rotationOrigin ?? anchor
        let place = CGAffineTransform(
            translationX: anchor.x - localAnchor.x,
            y: anchor.y - localAnchor.y + CGFloat(baselineOffset)
        )
        // Screen space is y-down, so a visually counter-clockwise ASS angle is a negative matrix angle.
        let spin = CGAffineTransform(translationX: -origin.x, y: -origin.y)
            .concatenating(CGAffineTransform(rotationAngle: -rotationDegrees * .pi / 180))
            .concatenating(CGAffineTransform(translationX: origin.x, y: origin.y))
        let toRect = CGAffineTransform(
            scaleX: rect.width / playResolution.width,
            y: rect.height / playResolution.height
        )
        .concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY))
        return place.concatenating(spin).concatenating(toRect)
    }

    /// The point the drawing's bounding box is aligned to, in PlayRes units.
    private var anchorPoint: CGPoint {
        if let position { return position }
        let width = playResolution.width
        let height = playResolution.height
        let x: CGFloat
        switch column {
        case 0: x = margins.left
        case 1: x = width / 2
        default: x = width - margins.right
        }
        let y: CGFloat
        switch row {
        case 0: y = height - margins.vertical
        case 1: y = height / 2
        default: y = margins.vertical
        }
        return CGPoint(x: x, y: y)
    }

    /// The bounding-box point of the drawing that sits on the anchor, in local units.
    private func localAnchorPoint(in bounds: CGRect) -> CGPoint {
        let x: CGFloat
        switch column {
        case 0: x = bounds.minX
        case 1: x = bounds.midX
        default: x = bounds.maxX
        }
        let y: CGFloat
        switch row {
        case 0: y = bounds.maxY
        case 1: y = bounds.midY
        default: y = bounds.minY
        }
        return CGPoint(x: x, y: y)
    }

    /// 0 = left, 1 = centre, 2 = right.
    private var column: Int {
        (alignment - 1) % 3
    }

    /// 0 = bottom, 1 = middle, 2 = top.
    private var row: Int {
        (alignment - 1) / 3
    }
}
