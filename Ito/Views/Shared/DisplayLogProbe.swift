import OSLog
import SwiftUI
import UIKit

/// Writes a line to the "display" debug log whenever the display or the area this view fills changes: folding,
/// rotation, safe-area insets, regions the system reserves, size classes. Testers copy those lines from Debug Logs,
/// because real foldables report geometry the simulator does not.
///
/// It records geometry and the device model only, never what is being read or played. It is an invisible background
/// and reads layout without influencing it.
struct DisplayLogProbe: UIViewRepresentable {
    /// What the probe fills, such as "app" or "player controls".
    let name: String

    func makeUIView(context: Context) -> DisplayLogProbeView {
        DisplayLogProbeView(name: name)
    }

    func updateUIView(_ view: DisplayLogProbeView, context: Context) {}
}

final class DisplayLogProbeView: UIView {
    /// Hinge movement below this many degrees is not worth a line.
    private static let hingeStep = 15.0
    /// Changes arrive in bursts; the state is read once more after this delay, in case the last change came without one.
    private static let settleDelay: UInt64 = 700_000_000
    private static let launch = ProcessInfo.processInfo.systemUptime
    private static var wroteDevice = false
    /// The hinge moves for every probe at once; one line for it is enough.
    private static var lastHinge: String?

    private let name: String
    private let write: (String) -> Void
    private var lastState: String?
    private var hinge: String?
    private var settling: Task<Void, Never>?

    init(name: String, write: @escaping (String) -> Void = { AppLogger.display.notice("\($0, privacy: .public)") }) {
        self.name = name
        self.write = write
        _ = Self.launch
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        for event in [UIApplication.didBecomeActiveNotification, UIDevice.orientationDidChangeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(systemChanged), name: event, object: nil)
        }
        if #available(iOS 27.1, *) {
            addInteraction(UIHingeInteraction { [weak self] _, update in
                guard let self else { return }
                hinge = update.hinge.map(Self.describe)
                if window != nil, let hinge, hinge != Self.lastHinge {
                    Self.lastHinge = hinge
                    log("hinge \(hinge)")
                }
                record("hinge")
            })
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window == nil else { return record("shown") }
        settling?.cancel()
        if lastState != nil { log("hidden") }
        lastState = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        record("layout")
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        record("insets")
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        record("traits")
    }

    @objc private func systemChanged(_ notification: Notification) {
        record(notification.name == UIDevice.orientationDidChangeNotification ? "rotated" : "active")
    }

    /// Writes the current state if it differs from the last line. The hinge alone moving is not a difference.
    private func record(_ event: String) {
        guard let window else { return }
        let state = describe(in: window)
        if state != lastState {
            lastState = state
            if !Self.wroteDevice {
                Self.wroteDevice = true
                log(Self.device)
            }
            log("\(event) | \(state) | hinge \(hinge ?? "none")")
        }
        guard event != "settled" else { return }
        settling?.cancel()
        settling = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.settleDelay)
            guard !Task.isCancelled else { return }
            self?.record("settled")
        }
    }

    private func log(_ text: String) {
        let elapsed = String(format: "%.3f", ProcessInfo.processInfo.systemUptime - Self.launch)
        write("+\(elapsed)s [\(name)] \(text)")
    }

    // MARK: - Description

    private func describe(in window: UIWindow) -> String {
        let screen = window.windowScene?.screen
        var parts = [
            "view \(Self.describe(convert(bounds, to: window))) insets \(Self.describe(safeAreaInsets))",
            "window \(Self.describe(window.convert(window.bounds, to: window.screen.coordinateSpace)))"
                + " insets \(Self.describe(window.safeAreaInsets))"
        ]
        if let screen {
            parts.append("screen \(Self.describe(screen.bounds.size))"
                + " @\(Self.describe(screen.scale))x px \(Self.describe(screen.nativeBounds.size))"
                + " native @\(Self.describe(screen.nativeScale))x")
        }
        parts.append(Self.describe(window.windowScene?.interfaceOrientation))
        parts.append("width \(Self.describe(traitCollection.horizontalSizeClass))"
            + " height \(Self.describe(traitCollection.verticalSizeClass))")
        if effectiveUserInterfaceLayoutDirection == .rightToLeft { parts.append("right-to-left") }
        parts.append("status bar \(window.windowScene?.statusBarManager?.isStatusBarHidden == true ? "hidden" : "shown")")
        if #available(iOS 27.1, *) {
            parts += regions(.occlusion, named: "occluded") + regions(.division, named: "divided")
        }
        return parts.joined(separator: " | ")
    }

    @available(iOS 27.1, *)
    private func regions(_ kind: UIView.ReservedRegion.Kind, named name: String) -> [String] {
        reservedRegions(kind: kind, options: .includeInactive).map { region in
            "\(name) \(Self.describe(region.frame)) margins \(Self.describe(region.margins))\(region.isActive ? "" : " inactive")"
        }
    }

    /// The app version, device model and iOS version, written once per launch.
    private static var device: String {
        let info = Bundle.main.infoDictionary
        var system = utsname()
        uname(&system)
        let machine = withUnsafeBytes(of: &system.machine) { String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8) }
        let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"].map { "\($0) simulator" }
        return "Ito \(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?"))"
            + " | \(simulated ?? machine ?? "?") | iOS \(UIDevice.current.systemVersion)"
    }

    @available(iOS 27.1, *)
    private static func describe(_ hinge: UIHinge) -> String {
        let status = switch hinge.status {
        case .closed: "closed"
        case .partiallyOpen: "partly open"
        case .fullyOpen: "open"
        default: "unknown"
        }
        let degrees = hinge.angle * 180 / .pi
        return "\(status) \(Int((degrees / hingeStep).rounded() * hingeStep))°"
    }

    private static func describe(_ orientation: UIInterfaceOrientation?) -> String {
        switch orientation {
        case .portrait: "portrait"
        case .portraitUpsideDown: "portrait upside down"
        case .landscapeLeft: "landscape left"
        case .landscapeRight: "landscape right"
        default: "orientation unknown"
        }
    }

    private static func describe(_ sizeClass: UIUserInterfaceSizeClass) -> String {
        switch sizeClass {
        case .compact: "compact"
        case .regular: "regular"
        default: "unspecified"
        }
    }

    private static func describe(_ rect: CGRect) -> String {
        "\(describe(rect.minX)),\(describe(rect.minY)) \(describe(rect.size))"
    }

    private static func describe(_ size: CGSize) -> String {
        "\(describe(size.width))x\(describe(size.height))"
    }

    private static func describe(_ insets: UIEdgeInsets) -> String {
        "T\(describe(insets.top)) L\(describe(insets.left)) B\(describe(insets.bottom)) R\(describe(insets.right))"
    }

    private static func describe(_ value: CGFloat) -> String {
        String(format: "%g", Double((value * 10).rounded() / 10))
    }
}
