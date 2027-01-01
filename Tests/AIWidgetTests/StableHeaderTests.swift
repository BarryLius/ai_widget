import AppKit
import XCTest
@testable import AIWidget

final class StableHeaderTests: XCTestCase {
    private func tree(open: Bool, spacer: CGFloat = 0) -> Object {
        let toggle: Object = ["type": "button", "id": "toggle", "text": "每日趋势 · Mtok · 30天",
                              "size": 10, "height": 15, "disclosure": open, "textAlign": "left"]
        var group = [toggle]
        if open { group.append(["type": "spacer", "height": 185.75]) }
        let elements: [Object] = [
            ["type": "spacer", "height": spacer],
            ["type": "text", "text": "AI USAGE", "size": 17, "bold": true, "height": 23.25],
            ["type": "text", "text": "Claude Code", "size": 18, "bold": true, "height": 19.8],
            ["type": "text", "text": "每周 73%", "size": 22, "bold": true, "height": 22],
            ["type": "progress", "height": 8, "value": 0.73, "color": "#E63946"],
            ["type": "text", "text": "余量 27% · 1d 20h 后重置", "size": 11],
            ["type": "column", "id": "trend", "gap": 6, "children": group]
        ]
        return ["type": "column", "padding": 18, "gap": 8, "background": "#FFFFFF", "children": elements]
    }

    @MainActor
    private func host() -> DesktopPanel {
        _ = NSApplication.shared
        let panel = DesktopPanel(Placement([:], fallback: CGPoint(x: 53, y: 27)))
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        return panel
    }

    @MainActor
    private func captureHeader(_ panel: DesktopPanel) throws -> Data {
        let view = try XCTUnwrap(panel.contentView)
        view.displayIfNeeded()
        let rect = CGRect(x: 24, y: view.isFlipped ? 11 : view.bounds.maxY - 119, width: 176, height: 108)
        let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: rect))
        view.cacheDisplay(in: rect, to: image)
        let base = try XCTUnwrap(image.bitmapData)
        var bytes = Data()
        for row in 0..<image.pixelsHigh {
            bytes.append(base + row * image.bytesPerRow, count: image.pixelsWide * image.bitsPerPixel / 8)
        }
        return bytes
    }

    @MainActor
    func testOpeningAndClosingPreserveRenderedHeaderAtFractionalScale() throws {
        let panel = host()
        defer { panel.finishTransition(); panel.close() }
        let script = try WidgetScript(directory: project.appendingPathComponent("Widgets/ai"))
        panel.present(tree(open: false), script: script, dark: false)
        let baseline = try captureHeader(panel)
        XCTAssertNotEqual(baseline.min(), baseline.max())
        let top = panel.frame.maxY
        let timer = Date().addingTimeInterval(2)
        var maxChannelChange = 0
        var maxScaleError: CGFloat = 0
        for open in [true, false] {
            panel.present(tree(open: open), script: script, dark: false, interactive: true)
            repeat {
                RunLoop.current.run(until: Date().addingTimeInterval(0.015))
                XCTAssertEqual(panel.frame.maxY, top, accuracy: 0.01)
                let unit = panel.canvas.convert(CGSize(width: 1, height: 1), to: nil)
                maxScaleError = max(maxScaleError, abs(abs(unit.height) - abs(unit.width)))
                let pixels = try captureHeader(panel)
                XCTAssertEqual(pixels.count, baseline.count)
                if pixels != baseline {
                    for (a, b) in zip(pixels, baseline) {
                        maxChannelChange = max(maxChannelChange, abs(Int(a) - Int(b)))
                    }
                }
            } while panel.canvas.isTransitioning && Date() < timer
            XCTAssertFalse(panel.canvas.isTransitioning)
        }
        // A single CALayer backing scale must match both axes. Tiny antialias
        // differences are allowed, but a glyph edge shifting a pixel is not.
        XCTAssertLessThan(maxScaleError, 0.00001)
        XCTAssertLessThanOrEqual(maxChannelChange, 24)
    }

    @MainActor
    func testCollapseAtBottomDoesNotBounceTheViewport() throws {
        let panel = host()
        defer { panel.finishTransition(); panel.close() }
        let script = try WidgetScript(directory: project.appendingPathComponent("Widgets/ai"))
        let spacer = try XCTUnwrap(NSScreen.screens.first).visibleFrame.height / script.manifest.scale
        panel.present(tree(open: true, spacer: spacer), script: script, dark: false)
        let clip = panel.viewport.contentView
        let document = try XCTUnwrap(clip.documentView)
        clip.scroll(to: CGPoint(x: 0, y: document.frame.height - clip.bounds.height))
        var previous = clip.bounds.minY
        XCTAssertGreaterThan(previous, 0)
        let deadline = Date().addingTimeInterval(1)
        panel.present(tree(open: false, spacer: spacer), script: script, dark: false, interactive: true)
        repeat {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            let offset = clip.bounds.minY
            XCTAssertGreaterThanOrEqual(offset, 0)
            XCTAssertLessThanOrEqual(offset, previous + 0.5)
            previous = offset
        } while panel.canvas.isTransitioning && Date() < deadline
        XCTAssertFalse(panel.canvas.isTransitioning)
        XCTAssertEqual(clip.bounds.maxY, document.frame.height, accuracy: 1)
    }
}
