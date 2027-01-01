import AppKit
import XCTest
@testable import AIWidget

final class ChartAnimationTests: XCTestCase {
    @MainActor
    func testDetailEaseMatchesOriginalWebKitTimeline() {
        // Measured using the original CSS at 130 ms. The title has the same
        // timeline as row zero; the others use animation-fill-mode: both.
        for (index, expected) in [0.8024, 0.6301, 0.3655, 0.0890].enumerated() {
            XCTAssertEqual(CanvasChart.detailProgress(elapsed: 0.130, row: index), expected, accuracy: 0.0002)
            XCTAssertEqual(CanvasChart.detailProgress(elapsed: 0.035 * Double(index), row: index), 0)
            XCTAssertEqual(CanvasChart.detailProgress(elapsed: 0.260 + 0.035 * Double(index), row: index), 1, accuracy: 0.0001)
        }
        XCTAssertEqual(CanvasChart.detailProgress(elapsed: 0.260, row: 3), 0.8826, accuracy: 0.0002)
    }

    @MainActor
    func testLastRowCanSlideThroughSummaryGapWithoutChangingLayoutOrHitArea() throws {
        _ = NSApplication.shared
        let canvas = WidgetCanvas(frame: CGRect(x: 0, y: 0, width: 280, height: 500))
        let rows = Array(repeating: ["name": "Model", "value": "42 tokens"], count: 4)
        let days: [Object] = [["date": "2027-01-04", "value": 1, "lines": rows]]
        let plot: Object = ["type": "heatmap", "id": "plot", "points": days]
        for gap in [9, 2, 0] {
            let children: [Object] = [plot, ["type": "spacer", "height": gap],
                                      ["type": "text", "height": 14, "text": "Total"]]
            let height = canvas.update(["type": "column", "children": children],
                                       width: 280, directory: project, dark: false)
            let chart = try XCTUnwrap(canvas.subviews.first as? CanvasChart)
            XCTAssertEqual(height, chart.preferredHeight + CGFloat(gap) + 14)
            XCTAssertEqual(chart.frame.height, chart.preferredHeight + CGFloat(min(gap, 5)))
            XCTAssertNil(chart.hitTest(CGPoint(x: 5, y: chart.preferredHeight + 1)))
        }
    }

    @MainActor
    private func image(_ chart: CanvasChart) throws -> NSBitmapImageRep {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 540, pixelsHigh: 640,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        context.cgContext.translateBy(x: 0, y: 640)
        context.cgContext.scaleBy(x: 2, y: -2)
        NSColor.white.setFill()
        chart.bounds.fill()
        chart.draw(chart.bounds)
        return bitmap
    }

    @MainActor
    private func coverage(_ bitmap: NSBitmapImageRep, _ rect: CGRect) throws -> CGFloat {
        var sum: CGFloat = 0
        for y in Int(rect.minY * 2)..<Int(rect.maxY * 2) {
            for x in Int(rect.minX * 2)..<Int(rect.maxX * 2) {
                let color = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                sum += 1 - color.greenComponent
            }
        }
        return sum
    }

    @MainActor
    func testModeFadesOnlyPlotWhileHoverStaggersDetailedRows() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 270, height: 320),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let chart = CanvasChart()
        window.contentView = chart
        defer { window.contentView = nil }
        var time = 100.0
        chart.mediaTime = { time }
        let rows = Array(repeating: ["name": "Model", "value": "123 tokens"], count: 4)
        let points: [Object] = [["date": "2027-01-04", "detail": "Jan 4", "value": 12, "lines": rows]]
        let node: Object = ["type": "barChart", "height": 80, "color": "#000000",
                            "startLabel": "Jan 4", "endLabel": "Jan 4", "points": points]
        chart.configure(node, theme: CanvasTheme(dark: false))
        let finalFrame = try image(chart)
        let plot = CGRect(x: 3, y: 5, width: 6, height: 60)
        let axis = CGRect(x: 0, y: 86, width: 65, height: 13)
        let header = CGRect(x: 0, y: 114, width: 85, height: 22)
        let first = CGRect(x: 0, y: 137, width: 3, height: 36)
        let fourth = first.offsetBy(dx: 0, dy: 111)
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        chart.changeMode(keeping: chart.selected, animated: true)
        for (elapsed, expected) in [(0.0, 0.0), (0.07, 0.4085), (0.14, 0.8024), (0.28, 1.0)] {
            time = 100 + elapsed
            let bitmap = try image(chart)
            let ratio = try coverage(bitmap, plot) / coverage(finalFrame, plot)
            XCTAssertEqual(ratio, reduced ? 1 : expected, accuracy: 0.025)
            for fixed in [axis, header, first, fourth] {
                let baseline = try coverage(finalFrame, fixed)
                XCTAssertGreaterThan(baseline, 0)
                XCTAssertEqual(try coverage(bitmap, fixed), baseline, accuracy: 0.01)
            }
        }

        func enter(_ x: CGFloat) throws {
            let p = chart.convert(CGPoint(x: x, y: 10), to: nil)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: p, modifierFlags: [],
                timestamp: time, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 0, pressure: 0))
            chart.mouseMoved(with: event)
        }
        time = 101
        try enter(5)
        time += 0.08
        try enter(6) // Pointer motion within the same day must not restart the fade.
        let halfway = try image(chart)
        let firstRatio = try coverage(halfway, first) / coverage(finalFrame, first)
        XCTAssertEqual(firstRatio, reduced ? 1 : CanvasChart.detailProgress(elapsed: 0.08, row: 0), accuracy: 0.03)
        XCTAssertEqual(try coverage(halfway, fourth), reduced ? try coverage(finalFrame, fourth) : 0, accuracy: 0.01)
        XCTAssertEqual(try coverage(halfway, plot), try coverage(finalFrame, plot))
        time += 0.32
        XCTAssertEqual(try coverage(image(chart), fourth), try coverage(finalFrame, fourth))
        chart.mouseExited(with: NSEvent())
        try enter(5)
        if !reduced { XCTAssertEqual(try coverage(image(chart), header), 0) }
    }
}
