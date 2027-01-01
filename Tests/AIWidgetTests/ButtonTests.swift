import AppKit
import XCTest
@testable import AIWidget

final class ButtonTests: XCTestCase {
    @MainActor
    private func host() -> (NSWindow, WidgetCanvas) {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 170, height: 34),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let canvas = WidgetCanvas()
        window.contentView = canvas
        canvas.bounds.size = CGSize(width: 200, height: 40)
        return (window, canvas)
    }

    @MainActor
    private func inkBounds(_ button: NSButton, lightInk: Bool) throws -> CGRect {
        let bitmap = try XCTUnwrap(button.bitmapImageRepForCachingDisplay(in: button.bounds))
        button.cacheDisplay(in: button.bounds, to: bitmap)
        let dx = button.bounds.width / CGFloat(bitmap.pixelsWide)
        let dy = button.bounds.height / CGFloat(bitmap.pixelsHigh)
        var result = CGRect.null
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.8,
                      lightInk ? c.greenComponent > 0.75 : c.greenComponent < 0.3 else { continue }
                result = result.union(CGRect(x: CGFloat(x) * dx, y: CGFloat(y) * dy, width: dx, height: dy))
            }
        }
        return result
    }

    @MainActor
    func testChartModeLabelsAreCenteredAndKeepContrastOnHover() throws {
        let (window, canvas) = host()
        defer { window.orderOut(nil) }
        for dark in [false, true] {
            let ink = dark ? "#F5F5F7" : "#111111"
            let card = dark ? "#2C2C2E" : "#FFFFFF"
            for title in ["柱状", "账期", "热力"] {
                var node: Object = ["type": "button", "id": "mode", "text": title, "textAlign": "center",
                                    "size": 9, "bold": true, "height": 18, "color": "#909090",
                                    "background": card, "hoverColor": ink, "radius": 6]
                canvas.update(node, width: 39, directory: Files.resources, dark: dark)
                let button = try XCTUnwrap(canvas.subviews.first as? NSButton)
                XCTAssertTrue(try inkBounds(button, lightInk: dark).isNull)
                button.mouseEntered(with: NSEvent())
                let bounds = try inkBounds(button, lightInk: dark)
                XCTAssertEqual(bounds.midX, button.bounds.midX, accuracy: 0.8)
                XCTAssertEqual(bounds.midY, button.bounds.midY, accuracy: 0.8)
                node["background"] = ink
                node["color"] = card
                node["selected"] = true
                canvas.update(node, width: 39, directory: Files.resources, dark: dark)
                let selected = try inkBounds(button, lightInk: !dark)
                XCTAssertGreaterThan(selected.width, 12)
                button.mouseExited(with: NSEvent())
                XCTAssertEqual(try inkBounds(button, lightInk: !dark), selected)
            }
        }
    }

    @MainActor
    func testDisclosureTracksHoverAndOnlyTurnsOnAStateChange() throws {
        let (window, canvas) = host()
        defer { window.orderOut(nil) }
        func render(_ expanded: Bool) {
            let header: Object = ["type": "button", "id": "header", "text": "每日趋势", "textAlign": "left",
                                  "height": 17, "size": 10, "disclosure": expanded,
                                  "color": "#999999", "hoverColor": "#111111"]
            canvas.update(header, width: 200, directory: Files.resources, dark: false)
        }
        render(true)
        let button = try XCTUnwrap(canvas.subviews.first as? NSButton)
        let triangle = try XCTUnwrap(button.layer?.sublayers?.compactMap { $0 as? CAShapeLayer }.first)
        XCTAssertNil(triangle.animation(forKey: "turn"))
        XCTAssertEqual(triangle.transform.m12, 1, accuracy: 0.001)
        let base = triangle.fillColor
        button.mouseEntered(with: NSEvent())
        XCTAssertNotEqual(triangle.fillColor, base)
        button.mouseExited(with: NSEvent())
        XCTAssertEqual(triangle.fillColor, base)
        render(true)
        XCTAssertNil(triangle.animation(forKey: "turn"))
        render(false)
        XCTAssertEqual(triangle.transform.m12, 0, accuracy: 0.001)
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            XCTAssertNil(triangle.animation(forKey: "turn"))
        } else {
            XCTAssertEqual(triangle.animation(forKey: "turn")?.duration, 0.25)
        }
    }
}
