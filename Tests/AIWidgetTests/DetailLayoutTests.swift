import AppKit
import XCTest
@testable import AIWidget

final class DetailLayoutTests: XCTestCase {
    // Whole weeks starting on a Monday. Both chart types initially scroll to the right.
    private func tree(heat: Bool) -> Object {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        let monday = formatter.date(from: "2026-01-05")!
        let points: [Object] = (0..<(28 * 7)).map { index in
            let count = [1, 0, -1, 5, 2, 0, 4][index % 7]
            let lines: [Object] = count < 0 ? [["name": "无模型明细", "value": ""]] :
                (0..<count).map { ["name": "Model \($0)", "value": "120 tokens"] }
            return ["date": formatter.string(from: monday.addingTimeInterval(Double(index * 86400))),
                    "value": 1, "lines": lines]
        }
        let header: Object = ["type": "button", "id": "toggle", "text": "每日趋势", "disclosure": true]
        let plot: Object = ["type": heat ? "heatmap" : "barChart", "id": "plot", "points": points]
        let section: Object = ["type": "column", "id": "section", "gap": 7, "children": [header, plot]]
        let card: Object = ["type": "column", "padding": 10, "children": [section]]
        let next: Object = ["type": "button", "id": "next", "text": "下一张", "height": 22]
        return ["type": "column", "children": [card, next], "gap": 9, "padding": 8]
    }

    @MainActor
    private func verifyHover(heat: Bool) throws {
        _ = NSApplication.shared
        let script = try WidgetScript(directory: project.appendingPathComponent("Widgets/ai"))
        let panel = DesktopPanel(Placement([:], fallback: CGPoint(x: 12, y: 20)))
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        defer { panel.finishTransition(); panel.close() }
        let tree = tree(heat: heat)
        panel.present(tree, script: script, dark: false)
        let canvas = panel.canvas
        let chart = try XCTUnwrap(canvas.viewWithIdentifier("plot") as? CanvasChart)
        let next = try XCTUnwrap(canvas.viewWithIdentifier("next"))
        let top = panel.frame.maxY
        let origin = chart.convert(CGPoint.zero, to: canvas)
        let originalHeight = chart.frame.height
        let originalY = next.frame.minY
        let originalWindow = panel.frame.height
        let right = chart.bounds.width - 6
        func event(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat) throws -> NSEvent {
            let location = chart.convert(CGPoint(x: x, y: y), to: nil)
            return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: 1,
                clickCount: 1, pressure: 1))
        }

        // Shift the viewport one week back, so a reset to the right edge is detectable.
        let latest = chart.horizontalOffset
        let distance: CGFloat = heat ? 13 : 84
        chart.mouseDown(with: try event(.leftMouseDown, x: 100, y: 7))
        chart.mouseDragged(with: try event(.leftMouseDragged, x: 100 + distance, y: 7))
        chart.mouseUp(with: try event(.leftMouseUp, x: 100 + distance, y: 7))
        let offset = chart.horizontalOffset
        XCTAssertEqual(latest - offset, distance, accuracy: 0.1)
        XCTAssertGreaterThan(offset, 0)

        func hover(_ weekday: Int) throws -> CGFloat {
            let x = heat ? right : right - CGFloat(6 - weekday) * 12
            let y = heat ? 7 + CGFloat(weekday) * 13 : 7
            chart.mouseMoved(with: try event(.mouseMoved, x: x, y: y))
            RunLoop.current.run(until: Date().addingTimeInterval(0.35))
            let change = chart.frame.height - originalHeight
            XCTAssertEqual(chart.convert(CGPoint.zero, to: canvas), origin)
            XCTAssertEqual(panel.frame.maxY, top, accuracy: 0.5)
            XCTAssertEqual(next.frame.minY, originalY + change, accuracy: 0.5)
            XCTAssertEqual(panel.frame.height, originalWindow + change * script.manifest.scale, accuracy: 1)
            XCTAssertEqual(chart.horizontalOffset, offset, accuracy: 0.1)
            XCTAssertEqual(chart.selectedDate, String(format: "2026-07-%02d", 6 + weekday))
            XCTAssertTrue(chart.visibleRect.insetBy(dx: -1, dy: -1).contains(chart.bounds))
            XCTAssertNil(chart.subviews.first { $0 is NSScrollView })
            return chart.frame.height
        }

        let one = try hover(0)
        let empty = try hover(1)
        let hint = try hover(2)
        let five = try hover(3)
        XCTAssertEqual(originalHeight - empty, 4 * 37, accuracy: 1)
        XCTAssertEqual(one - empty, 37, accuracy: 1)
        XCTAssertGreaterThan(hint, empty)
        XCTAssertLessThan(hint, one)
        XCTAssertEqual(five - empty, 5 * 37, accuracy: 1)

        let date = try XCTUnwrap(chart.selectedDate)
        panel.present(tree, script: script, dark: true)
        let refreshed = try XCTUnwrap(canvas.viewWithIdentifier("plot") as? CanvasChart)
        XCTAssertEqual(refreshed.selectedDate, date)
        XCTAssertEqual(refreshed.horizontalOffset, offset, accuracy: 0.1)
        XCTAssertEqual(refreshed.frame.height, five, accuracy: 0.5)
        XCTAssertEqual(next.frame.minY, originalY + five - originalHeight, accuracy: 0.5)
    }

    @MainActor
    func testHeatmapFollowsHoveredModelCount() throws { try verifyHover(heat: true) }

    @MainActor
    func testBarsFollowHoveredModelCount() throws { try verifyHover(heat: false) }
}

private extension NSView {
    func viewWithIdentifier(_ name: String) -> NSView? {
        if identifier?.rawValue == name { return self }
        for child in subviews {
            if let result = child.viewWithIdentifier(name) { return result }
        }
        return nil
    }
}
