import AppKit
import XCTest
@testable import AIWidget

final class CanvasTests: XCTestCase {
    @MainActor
    private func host(width: CGFloat = 120) -> (NSWindow, WidgetCanvas) {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: 240),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let canvas = WidgetCanvas()
        window.contentView = canvas
        return (window, canvas)
    }

    @MainActor
    private func event(_ type: NSEvent.EventType, in view: NSView, x: CGFloat, y: CGFloat) throws -> NSEvent {
        let window = try XCTUnwrap(view.window)
        let location = view.convert(CGPoint(x: x, y: y), to: nil)
        return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                                                timestamp: 0, windowNumber: window.windowNumber,
                                                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
    }

    @MainActor
    func testClickAndBackgroundDragAreSeparateAndControlsAreReused() throws {
        let (window, canvas) = host()
        defer { window.orderOut(nil) }
        var clicks = [String]()
        var drags = 0
        canvas.onEvent = { clicks.append($0) }
        canvas.onDrag = { _ in drags += 1 }
        let tree: Object = ["type": "row", "padding": [5, 10], "gap": 4, "children": [
            ["type": "spacer"],
            ["type": "button", "id": "go", "text": "Go", "width": 32, "height": 20],
            ["type": "button", "id": "hide", "text": "Hidden", "hidden": true]
        ] as [Object]]
        let height = canvas.update(tree, width: 120, directory: Files.resources, dark: false)
        XCTAssertEqual(height, 30)
        let button = try XCTUnwrap(canvas.subviews.first as? NSButton)
        XCTAssertEqual(button.frame, CGRect(x: 78, y: 5, width: 32, height: 20))
        button.performClick(nil)
        XCTAssertEqual(clicks, ["go"])
        XCTAssertEqual(drags, 0)
        canvas.mouseDown(with: try event(.leftMouseDown, in: canvas, x: 2, y: 4))
        XCTAssertEqual(drags, 1)
        canvas.update(tree, width: 120, directory: Files.resources, dark: true)
        XCTAssertEqual(canvas.subviews.count, 1)
        XCTAssertTrue(canvas.subviews.first === button)
        canvas.update(["type": "text", "text": "OK"], width: 120, directory: Files.resources, dark: true)
        XCTAssertTrue(canvas.subviews.isEmpty)
    }

    @MainActor
    func testScaledChartHoverDragAndRefreshKeepLocalState() throws {
        let (window, canvas) = host()
        defer { window.orderOut(nil) }
        canvas.bounds.size.width = 144
        let points: [Object] = (1...30).map {
            ["date": String(format: "2026-12-%02d", $0), "value": $0, "detail": "day \($0)"]
        }
        let tree: Object = ["type": "barChart", "id": "bars", "points": points]
        var windowDrags = 0
        canvas.onDrag = { _ in windowDrags += 1 }
        canvas.update(tree, width: 144, directory: Files.resources, dark: false)
        let chart = try XCTUnwrap(canvas.subviews.first as? CanvasChart)
        XCTAssertEqual(chart.selectedDate, "2026-12-30")
        XCTAssertEqual(chart.horizontalOffset, 216)
        chart.mouseMoved(with: try event(.mouseMoved, in: chart, x: 5, y: 35))
        XCTAssertEqual(chart.selectedDate, "2026-12-19")
        chart.mouseDown(with: try event(.leftMouseDown, in: chart, x: 5, y: 35))
        chart.mouseDragged(with: try event(.leftMouseDragged, in: chart, x: 125, y: 35))
        chart.mouseUp(with: try event(.leftMouseUp, in: chart, x: 125, y: 35))
        XCTAssertEqual(chart.horizontalOffset, 96, accuracy: 0.01)
        XCTAssertEqual(windowDrags, 0)
        canvas.update(tree, width: 144, directory: Files.resources, dark: true)
        XCTAssertTrue(canvas.subviews.first === chart)
        XCTAssertEqual(chart.horizontalOffset, 96, accuracy: 0.01)
        chart.mouseMoved(with: try event(.mouseMoved, in: chart, x: 5, y: 35))
        XCTAssertEqual(chart.toolTip, "day 9")
    }

    @MainActor
    func testHeatmapUsesCalendarSlotsAndZeroDaysCanBeInspected() throws {
        let (window, canvas) = host()
        defer { window.orderOut(nil) }
        let points: [Object] = [
            ["date": "2026-12-31", "value": 0, "detail": "zero"],
            ["date": "2027-01-04", "value": 50, "detail": "Monday"]
        ]
        let tree: Object = ["type": "heatmap", "id": "heat", "points": points]
        canvas.update(tree, width: 120, directory: Files.resources, dark: true)
        let chart = try XCTUnwrap(canvas.subviews.first as? CanvasChart)
        XCTAssertEqual(chart.selectedDate, "2027-01-04")
        chart.mouseMoved(with: try event(.mouseMoved, in: chart, x: 18, y: 45))
        XCTAssertEqual(chart.toolTip, "zero")
        chart.mouseMoved(with: try event(.mouseMoved, in: chart, x: 18, y: 6))
        XCTAssertEqual(chart.toolTip, "zero") // Blank leading Monday.
        chart.mouseMoved(with: try event(.mouseMoved, in: chart, x: 33, y: 6))
        XCTAssertEqual(chart.toolTip, "Monday")
    }

    @MainActor
    func testNestedScrollForwardsWheelWhenShortOrAtAnEdge() throws {
        let (window, canvas) = host()
        defer { window.orderOut(nil) }
        let viewport = NSScrollView(frame: canvas.frame)
        window.contentView = viewport
        viewport.documentView = canvas

        func display(lines: Int) throws -> NSScrollView {
            let rows = Array(repeating: ["type": "text", "text": "Model", "height": 34] as Object, count: lines)
            let inner: Object = ["type": "scroll", "id": "details", "height": 68, "children": rows]
            let tree: Object = ["type": "column", "children": [inner, ["type": "spacer", "height": 600]]]
            let h = canvas.update(tree, width: 140, directory: Files.resources, dark: false)
            canvas.frame.size = CGSize(width: 120, height: ceil(h * 0.85))
            canvas.bounds.size = CGSize(width: 140, height: h)
            window.displayIfNeeded()
            return try XCTUnwrap(canvas.subviews.first as? NSScrollView)
        }
        func wheel(_ dy: Int32, over inner: NSScrollView) throws {
            let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                           wheel1: dy, wheel2: 0, wheel3: 0))
            let event = try XCTUnwrap(NSEvent(cgEvent: cg))
            let innerStart = inner.contentView.bounds.minY
            let outerStart = viewport.contentView.bounds.minY
            try XCTUnwrap(inner.documentView).scrollWheel(with: event)
            // AppKit can defer scrolling until the next display update.
            let deadline = Date().addingTimeInterval(1)
            while abs(inner.contentView.bounds.minY - innerStart) < 1,
                  abs(viewport.contentView.bounds.minY - outerStart) < 1, Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
        }

        let short = try display(lines: 1)
        try wheel(-32, over: short)
        XCTAssertGreaterThan(viewport.contentView.bounds.minY, 0)
        let inner = try display(lines: 5)
        let outerStart = viewport.contentView.bounds.minY
        try wheel(-32, over: inner)
        let middle = inner.contentView.bounds.minY
        XCTAssertGreaterThan(middle, 1)
        XCTAssertEqual(viewport.contentView.bounds.minY, outerStart)
        _ = try display(lines: 5)
        XCTAssertEqual(inner.contentView.bounds.minY, middle, accuracy: 1)

        let end = try XCTUnwrap(inner.documentView).frame.height - inner.contentView.bounds.height
        inner.contentView.scroll(to: CGPoint(x: 0, y: end - 0.25))
        try wheel(-32, over: inner)
        let outerEnd = viewport.contentView.bounds.minY
        XCTAssertGreaterThan(outerEnd, outerStart)
        try wheel(32, over: inner)
        XCTAssertEqual(viewport.contentView.bounds.minY, outerEnd)
        XCTAssertLessThan(inner.contentView.bounds.minY, end - 1)
        inner.contentView.scroll(to: .zero)
        try wheel(32, over: inner)
        XCTAssertLessThan(viewport.contentView.bounds.minY, outerEnd)
    }

    @MainActor
    func testLargeDetailScrollsWithRestOfWidget() throws {
        let (window, canvas) = host()
        defer { window.orderOut(nil) }
        let viewport = NSScrollView(frame: canvas.frame)
        window.contentView = viewport
        viewport.documentView = canvas
        let rows = Array(repeating: ["name": "Model", "value": "42 tokens"], count: 15)
        let days: [Object] = [["date": "2027-01-01", "value": 1, "lines": rows]]
        let chart: Object = ["type": "heatmap", "id": "plot", "points": days]
        let height = canvas.update(chart, width: 140, directory: Files.resources, dark: false)
        canvas.frame.size = CGSize(width: 120, height: ceil(height * 0.85))
        canvas.bounds.size = CGSize(width: 140, height: height)
        window.displayIfNeeded()
        let plot = try XCTUnwrap(canvas.subviews.first as? CanvasChart)
        XCTAssertEqual(plot.frame.height, 141.203125 + 15 * 37, accuracy: 0.001)
        XCTAssertTrue(plot.subviews.isEmpty)
        let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                       wheel1: -32, wheel2: 0, wheel3: 0))
        plot.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: cg)))
        let deadline = Date().addingTimeInterval(1)
        while viewport.contentView.bounds.minY < 1, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertGreaterThan(viewport.contentView.bounds.minY, 0)
        viewport.contentView.scroll(to: CGPoint(x: 0, y: canvas.frame.height - viewport.contentSize.height))
        XCTAssertEqual(plot.visibleRect.maxY, plot.bounds.maxY, accuracy: 1)
    }

    @MainActor
    func testGradientIsClippedToUsageInsteadOfStretchedToIt() throws {
        let (window, canvas) = host()
        defer { window.orderOut(nil) }
        let tree: Object = ["type": "progress", "height": 20, "value": 0.5,
                            "track": "#111111", "gradient": ["#00FF00", "#FF0000"], "stops": [0, 1]]
        canvas.update(tree, width: 120, directory: Files.resources, dark: false)
        let area = CGRect(x: 0, y: 0, width: 120, height: 20)
        let bitmap = try XCTUnwrap(canvas.bitmapImageRepForCachingDisplay(in: area))
        canvas.cacheDisplay(in: area, to: bitmap)
        func sample(_ x: Int) throws -> NSColor {
            try XCTUnwrap(bitmap.colorAt(x: x * bitmap.pixelsWide / 120, y: bitmap.pixelsHigh / 2)?
                .usingColorSpace(.sRGB))
        }
        let filled = try sample(47)
        XCTAssertGreaterThan(filled.greenComponent, filled.redComponent)
        XCTAssertGreaterThan(filled.redComponent, 0.20)
        XCTAssertEqual(try sample(80).greenComponent, 17.0 / 255.0, accuracy: 0.03)
    }
}
