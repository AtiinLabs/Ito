import Testing
import UIKit
@testable import Ito

@MainActor
struct DisplayLogProbeTests {
    private final class Lines {
        var all: [String] = []
        var states: [String] { all.filter { $0.contains(" | view ") } }
    }

    @Test func aChangedAreaIsLoggedOnceAndARepeatedLayoutIsNot() {
        let lines = Lines()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let probe = DisplayLogProbeView(name: "test") { lines.all.append($0) }
        probe.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
        window.addSubview(probe)
        probe.layoutIfNeeded()
        let shown = lines.states.count
        #expect(shown >= 1)

        probe.setNeedsLayout()
        probe.layoutIfNeeded()
        #expect(lines.states.count == shown)

        probe.frame = CGRect(x: 84, y: 0, width: 316, height: 800)
        probe.layoutIfNeeded()
        #expect(lines.states.count == shown + 1)
        #expect(lines.states.last?.contains("[test] layout | view 84,0 316x800") == true)
    }

    @Test func aRemovedViewSaysSoAndLogsAgainWhenItReturns() {
        let lines = Lines()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let probe = DisplayLogProbeView(name: "test") { lines.all.append($0) }
        window.addSubview(probe)
        let shown = lines.states.count

        probe.removeFromSuperview()
        #expect(lines.all.last?.hasSuffix("[test] hidden") == true)

        window.addSubview(probe)
        #expect(lines.states.count > shown)
    }
}
