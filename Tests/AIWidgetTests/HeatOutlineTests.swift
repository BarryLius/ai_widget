import AppKit
import XCTest
@testable import AIWidget

final class HeatOutlineTests: XCTestCase {
    /// Render at 2x even on non-Retina runners. Each 1.5 pt edge should occupy three pixels.
    @MainActor
    private func render(_ chart: CanvasChart, theme: CanvasTheme) throws -> NSBitmapImageRep {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 80,
            pixelsHigh: 282, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        context.cgContext.translateBy(x: 0, y: 282)
        context.cgContext.scaleBy(x: 2, y: -2)
        theme.surface.setFill()
        chart.bounds.fill()
        chart.draw(chart.bounds)
        return bitmap
    }

    @MainActor
    func testHoverOutlineDoesNotTintTheCellOrClipTheFirstAndLastColumns() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 40, height: 141),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let chart = CanvasChart()
        window.contentView = chart
        defer { window.orderOut(nil) }
        let points: [Object] = [
            ["date": "2027-01-04", "value": 0],
            ["date": "2027-01-11", "value": 1, "opacity": 0.16]
        ]
        let node: Object = ["type": "heatmap", "color": "#10A37F", "points": points]
        func move(_ x: CGFloat) throws {
            let point = chart.convert(CGPoint(x: x, y: 7.5), to: nil)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: point,
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 0, pressure: 0))
            chart.mouseMoved(with: event)
        }
        for dark in [false, true] {
            let theme = CanvasTheme(dark: dark)
            let ink = try XCTUnwrap(NSColor.canvasColor(dark ? "#F5F5F7" : "#111111"))
            chart.configure(node, theme: theme)
            let normal = try render(chart, theme: theme)
            for (center, outerEdge) in [(40, 26...28), (66, 77...79)] {
                try move(CGFloat(center) / 2)
                let hovered = try render(chart, theme: theme)
                for x in outerEdge {
                    let pixel = try XCTUnwrap(hovered.colorAt(x: x, y: 15)?.usingColorSpace(.sRGB))
                    XCTAssertEqual(pixel.redComponent, ink.redComponent, accuracy: 0.01)
                    XCTAssertEqual(pixel.greenComponent, ink.greenComponent, accuracy: 0.01)
                    XCTAssertEqual(pixel.blueComponent, ink.blueComponent, accuracy: 0.01)
                }
                XCTAssertEqual(normal.colorAt(x: center, y: 15), hovered.colorAt(x: center, y: 15))
                chart.mouseExited(with: NSEvent())
                let restored = try render(chart, theme: theme)
                XCTAssertEqual(normal.colorAt(x: outerEdge.lowerBound, y: 15),
                               restored.colorAt(x: outerEdge.lowerBound, y: 15))
            }
        }
    }
}
