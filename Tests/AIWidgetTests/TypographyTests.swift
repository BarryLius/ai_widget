import AppKit
import XCTest
@testable import AIWidget

final class TypographyTests: XCTestCase {
    @MainActor
    func testWebKitTextWidthsAndRegularChineseFallback() throws {
        _ = NSApplication.shared
        let cases: [(String, CGFloat, Int, CGFloat)] = [
            ("每日趋势 · Mtok · 30天", 10, 400, 103.976),
            ("每日用量 · 30天", 10, 400, 71.31),
            ("Claude Opus", 12, 700, 82.008),
            ("1k tokens · $0.24", 11, 400, 87.898),
            ("估算总计 (近 30 天)：", 11, 400, 108.369)
        ]
        for (text, size, weight, expected) in cases {
            let style: Object = ["size": size, "weight": weight]
            let value = CanvasPaint.styledText(text, style: style, color: .black)
            let line = CTLineCreateWithAttributedString(value)
            XCTAssertEqual(CTLineGetTypographicBounds(line, nil, nil, nil), expected, accuracy: 0.15, text)
            if text.hasPrefix("每日") {
                let font = try XCTUnwrap(value.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
                XCTAssertEqual(font, NSFont.systemFont(ofSize: 10, weight: .regular))
            }
        }
    }

    @MainActor
    func testFullChartHeightMatchesMeasuredWebKitLineBoxes() throws {
        _ = NSApplication.shared
        let rows = Array(repeating: ["name": "Claude Opus", "value": "1k tokens · $0.24"], count: 4)
        let data: [Object] = [["date": "2027-01-01", "value": 1, "lines": rows]]
        let heat: Object = ["type": "heatmap", "points": data]
        let bar: Object = ["type": "barChart", "height": 84, "startLabel": "12月3日", "endLabel": "1月1日", "points": data]
        // Height from the plot's top to the bottom of the last model, before the summary.
        XCTAssertEqual(CanvasChart.measuredHeight(heat), 607.187 - 317.984, accuracy: 0.01)
        XCTAssertEqual(CanvasChart.measuredHeight(bar), 600.203 - 317.984, accuracy: 0.01)
        let traffic: Object = ["type": "heatmap", "heatPaddingTop": 3, "points": []]
        XCTAssertEqual(CanvasChart.measuredHeight(traffic), 422.781 - 280.578, accuracy: 0.01)
    }
}
