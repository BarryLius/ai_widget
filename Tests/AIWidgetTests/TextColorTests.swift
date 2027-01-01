import AppKit
import XCTest
@testable import AIWidget

final class TextColorTests: XCTestCase {
    @MainActor
    func testSummaryLabelAndValueUseTheOriginalThemeColors() throws {
        _ = NSApplication.shared
        let prefix = "估算总计 (近 30 天)："
        let full = prefix + "10.9B tokens · $1472.52"
        for dark in [false, true] {
            let theme = CanvasTheme(dark: dark)
            let ink = dark ? "#F5F5F7" : "#111111"
            let muted = dark ? "#8E8E93" : "#9A9A9A"
            XCTAssertEqual(theme.muted, NSColor.canvasColor(muted))
            XCTAssertEqual(theme.ink, NSColor.canvasColor(ink))
            let style: Object = ["type": "text", "size": 11,
                                 "emphasis": ["start": prefix.utf16.count, "color": ink, "bold": true] as Object]
            let value = CanvasPaint.styledText(full, style: style, color: theme.muted)
            XCTAssertEqual(value.string, full)
            XCTAssertLessThan(value.size().width, 290)
            for index in 0..<value.length {
                let isAmount = index >= prefix.utf16.count
                XCTAssertEqual(value.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor,
                               isAmount ? theme.ink : theme.muted)
                let font = try XCTUnwrap(value.attribute(.font, at: index, effectiveRange: nil) as? NSFont)
                XCTAssertEqual(font.fontDescriptor.symbolicTraits.contains(.bold), isAmount)
            }
        }
    }

    func testMalformedEmphasisCannotSplitACharacterOrExceedTextBounds() throws {
        for position in [-1, 1, 4, Int.max] {
            var validator = ViewValidator(project)
            let style: Object = ["type": "text", "text": "📈30", "emphasis": ["start": position]]
            XCTAssertThrowsError(try validator.check(style))
        }
        var validator = ViewValidator(project)
        try validator.check(["type": "text", "text": "📈30", "emphasis": ["start": 2]])
    }
}
