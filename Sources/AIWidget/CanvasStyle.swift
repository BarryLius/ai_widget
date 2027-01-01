import AppKit

extension Dictionary where Key == String, Value == Any {
    func scalar(_ key: String, _ fallback: CGFloat = 0) -> CGFloat {
        guard let n = self[key] as? NSNumber, n.doubleValue.isFinite else { return fallback }
        return CGFloat(n.doubleValue)
    }

    func tint(_ key: String, _ fallback: NSColor) -> NSColor {
        (self[key] as? String).flatMap(NSColor.canvasColor) ?? fallback
    }

    var inset: CGSize {
        let pair = self["padding"] as? [NSNumber]
        if let pair, pair.count == 2 {
            return CGSize(width: pair[1].doubleValue, height: pair[0].doubleValue)
        }
        return CGSize(width: scalar("padding"), height: scalar("padding"))
    }

    private var fontWeight: Int {
        self["weight"] as? Int ?? (self["bold"] as? Bool == true ? 700 : 400)
    }

    var systemWeight: NSFont.Weight {
        switch fontWeight {
        case 900...: return .black
        case 800...: return .heavy
        case 700...: return .bold
        case 600...: return .semibold
        case 500...: return .medium
        case 400...: return .regular
        case 300...: return .light
        case 200...: return .thin
        default: return .ultraLight
        }
    }

    var canvasFont: NSFont {
        let size = Swift.max(1, scalar("size", 12))
        let bold = fontWeight >= 600
        let family = self["font"] as? String ?? "Futura"
        if family == "system" { return .systemFont(ofSize: size, weight: systemWeight) }
        if let font = NSFont(name: family + (bold ? "-Bold" : "-Medium"), size: size) { return font }
        if let font = NSFont(name: family, size: size) {
            return bold ? NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) : font
        }
        return .systemFont(ofSize: size, weight: systemWeight)
    }

    var canvasGradient: CGGradient? {
        guard let hex = self["gradient"] as? [String], hex.count > 1 else { return nil }
        let colors = hex.compactMap { NSColor.canvasColor($0)?.cgColor }
        guard colors.count == hex.count else { return nil }
        let stops = (self["stops"] as? [NSNumber])?.map { CGFloat($0.doubleValue) }
        let locations = stops?.count == colors.count ? stops : nil
        return CGGradient(colorsSpace: nil, colors: colors as CFArray, locations: locations)
    }
}

extension NSColor {
    static func canvasColor(_ text: String) -> NSColor? {
        guard text.first == "#", [7, 9].contains(text.utf8.count),
              var rgba = UInt64(text.dropFirst(), radix: 16) else { return nil }
        if text.utf8.count == 7 { rgba = (rgba << 8) | 255 }
        func channel(_ shift: Int) -> CGFloat { CGFloat((rgba >> shift) & 255) / 255 }
        return NSColor(srgbRed: channel(24), green: channel(16), blue: channel(8), alpha: channel(0))
    }
}

struct CanvasTheme {
    let dark: Bool
    // Use the same sRGB values as the JS labels, including the cool dark-theme grays.
    var ink: NSColor { .canvasColor(dark ? "#F5F5F7" : "#111111")! }
    var muted: NSColor { .canvasColor(dark ? "#8E8E93" : "#9A9A9A")! }
    var surface: NSColor { dark ? .canvasColor("#2C2C2E")! : .white }
    var track: NSColor { .canvasColor(dark ? "#3A3A3C" : "#F2EDE2")! }
    var line: NSColor { ink.withAlphaComponent(dark ? 0.12 : 0.10) }
}

enum CanvasPaint {
    static func round(_ rect: CGRect, _ radius: CGFloat, _ color: NSColor) {
        guard !rect.isEmpty else { return }
        color.setFill()
        let r = min(max(0, radius), rect.width / 2, rect.height / 2)
        NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
    }

    static func divider(_ rect: CGRect, _ color: NSColor) {
        let path = NSBezierPath()
        path.setLineDash([3, 3], count: 2, phase: 0)
        path.move(to: NSPoint(x: rect.minX, y: rect.midY))
        path.line(to: NSPoint(x: rect.maxX, y: rect.midY))
        color.setStroke()
        path.stroke()
    }

    private static let chinese = try! NSRegularExpression(pattern: #"[\p{Han}，。；：！？（）、]+"#)

    static func styledText(_ text: String, style: Object, color: NSColor, underline: Bool = false) -> NSAttributedString {
        let font = style.canvasFont
        let value = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
        let all = NSRange(location: 0, length: value.length)
        // A zero kern disables Futura's own pair positioning. Keep it for Latin
        // text unless tracking was specified, but retain full-width CJK punctuation.
        let tracking = style.scalar("tracking")
        if tracking != 0 { value.addAttribute(.kern, value: tracking, range: all) }
        if underline { value.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: all) }

        // Futura's regular face is named Medium. Its automatic Chinese fallback
        // inherits that weight, whereas WebKit uses the requested CSS weight.
        func useChineseFont(_ run: Object, in range: NSRange) {
            guard (run["font"] as? String ?? "Futura") == "Futura" else { return }
            for match in chinese.matches(in: text, range: range) {
                let fallback = NSFont.systemFont(ofSize: font.pointSize, weight: run.systemWeight)
                value.addAttributes([.font: fallback, .kern: tracking], range: match.range)
            }
        }
        useChineseFont(style, in: all)
        if let emphasis = style["emphasis"] as? Object, let range = emphasis.emphasisRange(in: text) {
            var suffix = style
            if emphasis["bold"] != nil { suffix["weight"] = nil; suffix["bold"] = emphasis["bold"] }
            if let weight = emphasis["weight"] { suffix["weight"] = weight }
            value.addAttributes([.font: suffix.canvasFont, .foregroundColor: emphasis.tint("color", color)], range: range)
            useChineseFont(suffix, in: range)
        }
        return value
    }

    static func label(_ text: String, in rect: CGRect, style: Object, color: NSColor, underline: Bool = false) {
        guard !text.isEmpty, !rect.isEmpty, let cg = NSGraphicsContext.current?.cgContext else { return }
        let value = styledText(text, style: style, color: color, underline: underline)
        let font = style.canvasFont
        var line = CTLineCreateWithAttributedString(value)
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        if width > rect.width + 0.01 {
            let token = NSAttributedString(string: "…", attributes: value.attributes(at: value.length - 1, effectiveRange: nil))
            guard let truncated = CTLineCreateTruncatedLine(line, rect.width, .end,
                                                           CTLineCreateWithAttributedString(token)) else { return }
            line = truncated
        }

        let button = style["type"] as? String == "button"
        let alignment = style["textAlign"] as? String ?? (button ? "center" : "left")
        let flush: CGFloat = alignment == "center" ? 0.5 : alignment == "right" ? 1 : 0
        var x = rect.minX + CTLineGetPenOffsetForFlush(line, flush, rect.width)
        // CSS line-height centers the font metrics in the line box. Do not
        // clip ascenders to the box or round every line to whole logical points.
        var y = rect.midY + (font.ascender + font.descender) * 0.5
        if button && alignment == "center" {
            let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            if !ink.isEmpty {
                x = rect.midX - ink.midX
                y = rect.midY + ink.midY
            }
        }
        cg.saveGState()
        let matrix = cg.textMatrix
        cg.setAllowsFontSmoothing(false)
        cg.setShouldSmoothFonts(false)
        cg.translateBy(x: x, y: y)
        cg.scaleBy(x: 1, y: -1)
        cg.textMatrix = .identity
        cg.textPosition = .zero
        CTLineDraw(line, cg)
        cg.textMatrix = matrix
        cg.restoreGState()
    }

    static func progress(_ node: Object, in rect: CGRect, theme: CanvasTheme) {
        let border = min(node.scalar("frameWidth"), rect.height / 2, rect.width / 2)
        if border > 0 {
            round(rect, rect.height / 2, node.tint("frameColor", theme.ink))
        }
        let track = rect.insetBy(dx: border, dy: border)
        guard !track.isEmpty else { return }
        let radius = node.scalar("radius", track.height / 2)
        round(track, radius, node.tint("track", theme.line))

        var fill = track
        fill.size.width *= min(1, max(0, node.scalar("value")))
        if !fill.isEmpty, let gradient = node.canvasGradient, let cg = NSGraphicsContext.current?.cgContext {
            cg.saveGState()
            let r = min(radius, fill.width / 2, fill.height / 2)
            cg.addPath(CGPath(roundedRect: fill, cornerWidth: r, cornerHeight: r, transform: nil))
            cg.clip()
            // The scale belongs to the full track, not the visible fraction.
            cg.drawLinearGradient(gradient, start: CGPoint(x: track.minX, y: track.midY),
                                  end: CGPoint(x: track.maxX, y: track.midY),
                                  options: [.drawsAfterEndLocation, .drawsBeforeStartLocation])
            cg.restoreGState()
        } else {
            round(fill, radius, node.tint("color", .systemGreen))
        }
        if node["ticks"] as? Bool == true {
            for i in 1...3 {
                let x = track.minX + CGFloat(i) * track.width / 4
                let tick = CGRect(x: x - 0.8, y: track.minY + 1, width: 1.6, height: track.height - 2)
                if border == 0 { round(tick.insetBy(dx: -1, dy: -1), 1.5, theme.surface) }
                round(tick, 0.8, theme.ink)
            }
        }
        if node["pace"] is NSNumber {
            let x = track.minX + min(1, max(0, node.scalar("pace"))) * track.width
            let mark = CGRect(x: x - 1.5, y: track.minY - 2, width: 3, height: track.height + 4)
            round(mark.insetBy(dx: -1.5, dy: -1.5), 3, theme.surface)
            round(mark, 1.5, .canvasColor("#3A9D5D")!)
        }
    }
}
