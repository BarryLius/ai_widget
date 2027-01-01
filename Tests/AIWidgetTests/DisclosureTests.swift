import AppKit
import XCTest
@testable import AIWidget

final class DisclosureTests: XCTestCase {
    private func tree(_ open: Bool, heat: Bool = false,
                      points: [Object] = [["date": "2027-01-01", "value": 12]]) -> Object {
        let header: Object = ["type": "button", "id": "toggle", "text": "每日趋势",
                              "height": 17, "disclosure": open, "textAlign": "left"]
        var content: [Object] = [header]
        if open {
            content.append(["type": "row", "children": [
                ["type": "button", "id": "bar", "height": 18, "selected": !heat, "text": "柱状"],
                ["type": "button", "id": "heat", "height": 18, "selected": heat, "text": "热力"]
            ] as [Object]])
            let type = heat ? "heatmap" : "barChart"
            content.append(["type": type, "id": type + ".sample", "points": points])
        }
        let section: Object = ["type": "column", "id": "section", "gap": 7, "children": content]
        let card: Object = ["type": "column", "padding": 10, "children": [section]]
        let below: Object = ["type": "button", "id": "next", "text": "下一张", "height": 22]
        return ["type": "column", "children": [card, below], "gap": 9, "padding": 8]
    }

    @MainActor
    func testRevealIsClippedAndKeepsTheHeaderAndTypeAtFullSize() throws {
        _ = NSApplication.shared
        let canvas = WidgetCanvas(frame: CGRect(x: 0, y: 0, width: 300, height: 600))
        func update(_ open: Bool, heat: Bool = false) -> CGFloat {
            canvas.update(tree(open, heat: heat), width: 300, directory: Files.resources, dark: false, animated: true)
        }
        let collapsed = update(false)
        XCTAssertFalse(canvas.isTransitioning)
        let header = try XCTUnwrap(canvas.subviews.first { $0.identifier?.rawValue == "toggle" })
        let headerStart = header.frame
        let below = try XCTUnwrap(canvas.subviews.first { $0.identifier?.rawValue == "next" })
        let belowStart = below.frame
        XCTAssertEqual(update(true), collapsed)
        let holder = try XCTUnwrap(canvas.subviews.first { $0.subviews.first is WidgetCanvas })
        let content = try XCTUnwrap(holder.subviews.first as? WidgetCanvas)
        let chart = try XCTUnwrap(content.subviews.first { $0 is CanvasChart })
        let chartSize = chart.bounds.size
        let full = content.frame.maxY
        XCTAssertTrue(holder.clipsToBounds)
        for t: CGFloat in [0.15, 0.5, 0.85, 1] {
            XCTAssertEqual(canvas.animate(to: t, width: 300), collapsed + t * full, accuracy: 0.001)
            XCTAssertEqual(header.frame, headerStart)
            XCTAssertEqual(chart.bounds.size, chartSize)
            XCTAssertEqual(holder.frame.height, t * full, accuracy: 0.001)
            XCTAssertEqual(holder.frame.minY, header.frame.maxY, accuracy: 0.001)
            XCTAssertEqual(below.frame.minY, belowStart.minY + t * full, accuracy: 0.001)
            XCTAssertEqual(below.frame.height, belowStart.height, accuracy: 0.001)
        }
        XCTAssertFalse(canvas.isTransitioning)
        XCTAssertEqual(update(false), collapsed + full)
        let halfway = canvas.animate(to: 0.5, width: 300)
        XCTAssertTrue(try XCTUnwrap(header.superview) === canvas)
        XCTAssertEqual(below.frame.minY, belowStart.minY + full / 2)
        XCTAssertEqual(update(true), halfway) // reverse without jumping
        XCTAssertTrue(chart.superview === content)
        XCTAssertEqual(canvas.animate(to: 1, width: 300), collapsed + full)
        XCTAssertEqual(update(true, heat: true), collapsed + full)
        XCTAssertTrue(canvas.isTransitioning)
        let heat = try XCTUnwrap(content.subviews.first { $0 is CanvasChart })
        XCTAssertEqual(CanvasChart.modeDuration, 0.28)
        XCTAssertNil(heat.layer?.animation(forKey: "mode"), "The detail panel must not fade with the plot")
        let heatHeight = canvas.animate(to: 1, width: 300)
        XCTAssertGreaterThan(heatHeight, collapsed + full)
        XCTAssertEqual(update(false), heatHeight)
        XCTAssertEqual(canvas.animate(to: 1, width: 300), collapsed)
        XCTAssertTrue(holder.subviews.isEmpty)
        XCTAssertEqual(below.frame, belowStart)
    }

    @MainActor
    func testSwitchingModesKeepsDetailsAndScrollsToMostRecentWithoutReplayingOnRefresh() throws {
        _ = NSApplication.shared
        let script = try WidgetScript(directory: project.appendingPathComponent("Widgets/ai"))
        let panel = DesktopPanel(Placement([:], fallback: CGPoint(x: 22, y: 46)))
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        defer { panel.finishTransition(); panel.close() }

        // 28 complete weeks, Monday through Sunday. Both modes need horizontal scrolling.
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        let monday = try XCTUnwrap(formatter.date(from: "2026-01-05"))
        let days: [Object] = (0..<196).map { index in
            let iso = formatter.string(from: monday.addingTimeInterval(Double(index) * 86400))
            let models = Array(repeating: ["name": "Model", "value": "120 tokens"], count: index == 192 ? 3 : 1)
            return ["date": iso, "value": 12, "detail": "Usage " + iso, "lines": models]
        }
        let bars = tree(true, points: Array(days.suffix(30)))
        let heat = tree(true, heat: true, points: days)
        panel.canvas.onEvent = { [weak panel] id in
            panel?.present(id == "heat" ? heat : bars, script: script, dark: false,
                           interactive: true, clickedID: id)
        }
        panel.present(bars, script: script, dark: false)
        let holder = try XCTUnwrap(panel.canvas.subviews.first { $0.subviews.first is WidgetCanvas })
        let content = try XCTUnwrap(holder.subviews.first as? WidgetCanvas)
        func current() throws -> CanvasChart {
            try XCTUnwrap(content.subviews.first { $0 is CanvasChart } as? CanvasChart)
        }
        func dragRight(_ chart: CanvasChart, shift: CGFloat, y: CGFloat) throws {
            func event(_ type: NSEvent.EventType, _ x: CGFloat) throws -> NSEvent {
                let location = chart.convert(CGPoint(x: x, y: y), to: nil)
                return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                    timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                    eventNumber: 1, clickCount: 1, pressure: 1))
            }
            let start = chart.horizontalOffset
            let x = chart.bounds.width - 6 - shift
            chart.mouseDown(with: try event(.leftMouseDown, x))
            chart.mouseDragged(with: try event(.leftMouseDragged, x + shift))
            chart.mouseUp(with: try event(.leftMouseUp, x + shift))
            XCTAssertEqual(chart.horizontalOffset, start - shift, accuracy: 0.01)
            panel.finishTransition()
        }
        func switchTo(_ id: String) throws -> CanvasChart {
            let button = try XCTUnwrap(content.subviews.first { $0.identifier?.rawValue == id } as? NSButton)
            button.performClick(nil)
            let chart = try current()
            let kind = id == "heat" ? "heatmap" : "barChart"
            XCTAssertEqual(chart.identifier?.rawValue, kind + ".sample")
            XCTAssertNil(chart.layer?.animation(forKey: "mode"))
            XCTAssertEqual(chart.isModeAnimating, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
            let deadline = Date().addingTimeInterval(1)
            while (chart.isModeAnimating || panel.canvas.isTransitioning) && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
            XCTAssertFalse(chart.isModeAnimating)
            return chart
        }
        let bar = try current()
        XCTAssertFalse(bar.isModeAnimating)
        let latest = bar.horizontalOffset
        XCTAssertGreaterThan(latest, 36)
        try dragRight(bar, shift: 36, y: 7)
        XCTAssertEqual(bar.selectedDate, "2026-07-16")
        let grid = try switchTo("heat")
        XCTAssertEqual(grid.selectedDate, "2026-07-16")
        XCTAssertEqual(grid.toolTip, "Usage 2026-07-16")
        let expected = CanvasChart.measuredHeight(["type": "heatmap", "points": [days[192]]])
        XCTAssertEqual(grid.frame.height, expected, accuracy: 0.01)
        // Drag four weeks left of the latest week and pick Monday, which lies
        // outside the 30-day chart. Its details should survive switching back.
        let latestWeek = grid.horizontalOffset
        XCTAssertGreaterThan(latestWeek, 52)
        try dragRight(grid, shift: 52, y: 7)
        let savedOffset = grid.horizontalOffset
        XCTAssertEqual(grid.selectedDate, "2026-06-15")
        panel.present(heat, script: script, dark: false)
        let refreshed = try current()
        XCTAssertFalse(refreshed.isModeAnimating)
        XCTAssertEqual(refreshed.horizontalOffset, savedOffset, accuracy: 0.01)
        XCTAssertEqual(refreshed.selectedDate, "2026-06-15")
        // An explicit click on the current mode replays the plot, unlike a refresh.
        let replay = try switchTo("heat")
        XCTAssertEqual(replay.horizontalOffset, latestWeek, accuracy: 0.01)
        XCTAssertEqual(replay.selectedDate, "2026-06-15")
        let restored = try switchTo("bar")
        XCTAssertEqual(restored.selectedDate, "2026-06-15")
        XCTAssertEqual(restored.toolTip, "Usage 2026-06-15")
        XCTAssertEqual(restored.horizontalOffset, latest, accuracy: 0.01)
        panel.present(bars, script: script, dark: true)
        let redrawn = try current()
        XCTAssertFalse(redrawn.isModeAnimating)
        XCTAssertEqual(redrawn.selectedDate, "2026-06-15")
    }

    @MainActor
    func testTransitionTimingAndRestoration() throws {
        _ = NSApplication.shared
        XCTAssertEqual(DesktopPanel.ease(0), 0)
        XCTAssertEqual(DesktopPanel.ease(0.5), 0.8024, accuracy: 0.001)
        XCTAssertEqual(DesktopPanel.ease(1), 1)
        let script = try WidgetScript(directory: project.appendingPathComponent("Widgets/traffic"))
        let panel = DesktopPanel(Placement([:], fallback: CGPoint(x: 15, y: 50)))
        panel.alphaValue = 0
        defer { panel.finishTransition(); panel.close() }
        panel.present(tree(true), script: script, dark: false)
        let open = panel.frame
        XCTAssertFalse(panel.canvas.isTransitioning)
        panel.present(tree(false), script: script, dark: false, interactive: true)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            XCTAssertTrue(panel.canvas.isTransitioning)
            XCTAssertEqual(panel.frame, open)
        }
        let deadline = Date().addingTimeInterval(1)
        while panel.canvas.isTransitioning && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            XCTAssertEqual(panel.frame.maxY, open.maxY, accuracy: 0.5)
        }
        XCTAssertFalse(panel.canvas.isTransitioning)
        XCTAssertLessThan(panel.frame.height, open.height)
        panel.present(tree(true), script: script, dark: true, interactive: true)
        panel.finishTransition()
        panel.orderOut(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(panel.isVisible)
    }
}
