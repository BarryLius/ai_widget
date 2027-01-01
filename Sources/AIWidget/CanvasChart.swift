import AppKit

/// One drawing surface per series. The viewport offsets are logical points, even in a scaled window.
final class CanvasChart: NSView {
    /// The detail panel outlives the visible series. The selected heatmap
    /// date can be older than the first day of the 30-day bar chart.
    struct Detail {
        let date: String
        let text: String
        let lines: [Object]
        fileprivate var fadeStarted: CFTimeInterval?
    }

    private struct Day {
        let value: CGFloat
        let detail: Detail
        let color: NSColor
        let month: Int
        let slot: Int
    }

    private var days: [Day] = []
    private var theme = CanvasTheme(dark: false)
    private var heat = false
    private var limit: CGFloat = 0
    private var peak: CGFloat = 1
    private var gradient: CGGradient?
    private var brand = NSColor.systemGreen
    private var plotHeight: CGFloat = 0
    private var heatInset: CGFloat = 2
    private var detailWeight = 800
    private var labels: [String] = []
    private var hovered: Int?
    private(set) var selected: Detail?
    private var displayLink: CADisplayLink?
    private var modeStart: CFTimeInterval?
    private var detailStart: CFTimeInterval? {
        get { selected?.fadeStarted }
        set { selected?.fadeStarted = newValue }
    }
    var mediaTime: () -> CFTimeInterval = CACurrentMediaTime
    static let modeDuration: TimeInterval = 0.28
    static let detailDuration: TimeInterval = 0.26
    static let rowDelay: TimeInterval = 0.035
    static let detailTravel: CGFloat = 5
    private lazy var tracking = NSTrackingArea(rect: .zero,
        options: [.activeAlways, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited], owner: self, userInfo: nil)
    private var grab: (x: CGFloat, offset: CGFloat)?
    var onDetailResize: (() -> Void)?

    private(set) var horizontalOffset: CGFloat = 0
    var selectedDate: String? { selected?.date }
    var isModeAnimating: Bool {
        guard let modeStart else { return false }
        return mediaTime() - modeStart < Self.modeDuration
    }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // The lower painting allowance remains available for dragging the card.
        if convert(point, from: superview).y >= preferredHeight { return nil }
        return super.hitTest(point)
    }

    private var strideX: CGFloat { heat ? 13 : 12 }
    // An 11 pt cell has 1 pt on either side in a 13 pt column. Leave room
    // for the remaining half point of the hover ring at both viewport edges.
    private var edgeAllowance: CGFloat { heat ? 0.5 : 0 }
    // Align the initial viewport to complete columns, including at fractional window scales.
    private var left: CGFloat {
        let axis: CGFloat = heat ? 14 - edgeAllowance : 0
        let available = max(0, bounds.width - axis - edgeAllowance)
        return axis + (extent > available && available > strideX ? available.truncatingRemainder(dividingBy: strideX) : 0)
    }
    private var columns: Int { heat ? (days.last?.slot ?? 0) / 7 + 1 : days.count }
    private var extent: CGFloat { CGFloat(columns) * strideX }
    private var maxOffset: CGFloat { max(0, extent + left + edgeAllowance - bounds.width) }

    // Logical line boxes measured before the widget's 0.85 transform.
    private static let axisLineHeight: CGFloat = 11.09375
    private static let monthLineHeight: CGFloat = 10.078125
    private static let headingHeight: CGFloat = 15.125
    private static let modelGap: CGFloat = 7
    private static let modelNameHeight: CGFloat = 15
    private static let modelValueHeight: CGFloat = 14
    private static let modelHeight = modelNameHeight + 1 + modelValueHeight

    private static func height(_ node: Object) -> CGFloat {
        guard node["type"] as? String == "heatmap" else { return node.scalar("height", 84) }
        let grid = max(2, node.scalar("heatPaddingTop", 2)) + 89 + 4 + monthLineHeight
        return max(grid, node.scalar("height"))
    }

    private static func headingTop(plot: CGFloat, hasAxis: Bool) -> CGFloat {
        // Scrollbar reserve, optional date axis, then 8 pt on either side of a 1 pt rule.
        plot + 4 + (hasAxis ? 3 + axisLineHeight : 0) + 8 + 1 + 8
    }

    private static func labels(_ node: Object) -> [String] {
        guard node["type"] as? String == "barChart",
              let start = node["startLabel"] as? String,
              let end = node["endLabel"] as? String else { return [] }
        return [start, end]
    }

    static func measuredHeight(_ node: Object) -> CGFloat {
        let points = node["points"] as? [Object] ?? []
        let day = points.last(where: { $0.scalar("value") > 0 }) ?? points.last
        let lines = day?["lines"] as? [Object] ?? []
        return headingTop(plot: height(node), hasAxis: !labels(node).isEmpty) + headingHeight + detailHeight(lines)
    }

    private static func rowHeight(_ row: Object) -> CGFloat {
        modelGap + ((row["value"] as? String ?? "").isEmpty ? 13 : modelHeight)
    }

    private static func detailHeight(_ lines: [Object]) -> CGFloat {
        lines.reduce(0) { $0 + rowHeight($1) }
    }

    private var headingTop: CGFloat { Self.headingTop(plot: plotHeight, hasAxis: !labels.isEmpty) }
    private var detailTop: CGFloat { headingTop + Self.headingHeight }
    var preferredHeight: CGFloat {
        detailTop + (selected.map { Self.detailHeight($0.lines) } ?? 0)
    }

    func configure(_ node: Object, theme: CanvasTheme) {
        self.theme = theme
        let wasHeat = heat
        let previousLast = days.last?.detail.date
        let previousSelected = selectedDate
        heat = node["type"] as? String == "heatmap"
        plotHeight = Self.height(node)
        heatInset = max(2, node.scalar("heatPaddingTop", 2))
        detailWeight = node["detailWeight"] as? Int ?? 800
        labels = Self.labels(node)
        brand = node.tint("color", .systemGreen)
        limit = node.scalar("limit")
        gradient = node.canvasGradient

        let points = node["points"] as? [Object] ?? []
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        var monday: Date?
        days = points.enumerated().map { index, value in
            let iso = value["date"] as? String ?? ""
            let parts = iso.split(separator: "-").compactMap { Int($0) }
            let amount = max(0, value.scalar("value"))
            var slot = index
            if heat, parts.count == 3,
               let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) {
                if monday == nil {
                    let weekday = (calendar.component(.weekday, from: date) + 5) % 7
                    monday = date.addingTimeInterval(-Double(weekday) * 86400)
                }
                if let monday {
                    slot = min(3660, max(0, Int(date.timeIntervalSince(monday) / 86400)))
                }
            }
            let base = value.tint("color", brand)
            let alpha = min(1, max(0, value.scalar("opacity", amount > 0 ? 1 : 0)))
            let color = heat ? (alpha > 0 ? base.withAlphaComponent(alpha) : theme.track) : base
            let detail = Detail(date: iso, text: value["detail"] as? String ?? iso,
                                lines: value["lines"] as? [Object] ?? [])
            return Day(value: amount, detail: detail, color: color,
                       month: parts.count == 3 ? parts[1] : 0, slot: slot)
        }
        peak = max(1, days.map(\.value).max() ?? 1)
        let reset = previousLast == nil || previousLast != days.last?.detail.date || wasHeat != heat
        horizontalOffset = reset ? maxOffset : min(horizontalOffset, maxOffset)
        if reset {
            hovered = nil
            selected = (days.last(where: { $0.value > 0 }) ?? days.last)?.detail
            stopAnimations()
        } else if let index = days.firstIndex(where: { $0.detail.date == previousSelected }) {
            let activeFade = detailStart
            selected = days[index].detail
            detailStart = activeFade
            if hovered != nil { hovered = index }
        } else {
            // A selection outside this mode's date range remains until the next hover.
            hovered = nil
        }
        refreshDetail()
        needsDisplay = true
    }

    func changeMode(keeping detail: Detail?, animated: Bool) {
        horizontalOffset = maxOffset
        hovered = nil
        stopAnimations()
        // Copy the original timestamp too. A mode click during a row's
        // 35 ms delay must neither finish nor replay the detail animation.
        if let detail { selected = detail }
        refreshDetail()
        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            modeStart = mediaTime()
            requestFrames()
        } else {
            detailStart = nil
        }
        needsDisplay = true
    }

    private func refreshDetail() {
        toolTip = selected?.text
        setAccessibilityLabel(toolTip)
    }

    // One short-lived display link drives both effects, including fast pointer
    // changes. Replacing the start timestamp also cancels any delayed old rows.
    private func requestFrames() {
        guard displayLink == nil, let screen = window?.screen ?? NSScreen.screens.first else { return }
        let link = screen.displayLink(target: self, selector: #selector(advance(_:)))
        displayLink = link
        link.add(to: .main, forMode: .common)
    }

    private func stopAnimations() {
        displayLink?.invalidate()
        displayLink = nil
        modeStart = nil
        detailStart = nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { stopAnimations() }
    }

    override func viewDidHide() {
        super.viewDidHide()
        stopAnimations()
    }

    @objc private func advance(_ link: CADisplayLink) {
        guard displayLink === link else { return }
        if window == nil || isHiddenOrHasHiddenAncestor || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            stopAnimations()
            needsDisplay = true
            return
        }
        let now = mediaTime()
        if let start = modeStart {
            setNeedsDisplay(CGRect(x: 0, y: 0, width: bounds.width, height: plotHeight + 4))
            if now - start >= Self.modeDuration { modeStart = nil }
        }
        if let start = detailStart {
            let last = max(0, (selected?.lines.count ?? 0) - 1)
            let rect = CGRect(x: 0, y: headingTop, width: bounds.width, height: max(0, bounds.height - headingTop))
            setNeedsDisplay(rect)
            if now - start >= Self.detailDuration + Double(last) * Self.rowDelay { detailStart = nil }
        }
        if modeStart == nil && detailStart == nil { stopAnimations() }
    }

    static func detailProgress(elapsed: TimeInterval, row: Int) -> CGFloat {
        DesktopPanel.ease((elapsed - Double(row) * rowDelay) / detailDuration)
    }

    private func drawDetail(_ cg: CGContext, elapsed: TimeInterval?, row: Int, content: () -> Void) {
        let progress = elapsed.map { Self.detailProgress(elapsed: $0, row: row) } ?? 1
        guard progress > 0 else { return }
        cg.saveGState()
        cg.setAlpha(progress)
        cg.translateBy(x: 0, y: Self.detailTravel * (1 - progress))
        content()
        cg.restoreGState()
    }

    private func drawDetails(_ lines: [Object], dirtyRect: CGRect, cg: CGContext, elapsed: TimeInterval?) {
        var top = detailTop
        for (index, line) in lines.enumerated() {
            let height = Self.rowHeight(line)
            let y = top + Self.modelGap
            top += height
            guard y <= dirtyRect.maxY, top + Self.detailTravel >= dirtyRect.minY else { continue }
            drawDetail(cg, elapsed: elapsed, row: index) {
                let name = line["name"] as? String ?? ""
                guard let value = line["value"] as? String, !value.isEmpty else {
                    CanvasPaint.label(name, in: CGRect(x: 0, y: y, width: bounds.width, height: 13),
                                      style: ["size": 10], color: theme.muted)
                    return
                }
                CanvasPaint.round(CGRect(x: 0, y: y, width: 3, height: Self.modelHeight), 1.5, brand)
                let nameBox = CGRect(x: 12, y: y, width: bounds.width - 12, height: Self.modelNameHeight)
                let valueBox = CGRect(x: 12, y: nameBox.maxY + 1, width: bounds.width - 12, height: Self.modelValueHeight)
                CanvasPaint.label(name, in: nameBox, style: ["size": 12, "weight": 700], color: theme.ink)
                CanvasPaint.label(value, in: valueBox, style: ["size": 11, "weight": 400], color: theme.muted)
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        let now = mediaTime()
        if dirtyRect.minY < plotHeight + 4 {
            let progress = modeStart.map { DesktopPanel.ease((now - $0) / Self.modeDuration) } ?? 1
            cg.saveGState()
            cg.setAlpha(progress)
            drawPlot(cg)
            cg.restoreGState()
        }
        // The bar chart's date axis and the detail panel are outside viewfade.
        for (index, label) in labels.enumerated() {
            let alignment = index == 0 ? "left" : "right"
            let rect = CGRect(x: 0, y: plotHeight + 7, width: bounds.width, height: Self.axisLineHeight)
            CanvasPaint.label(label, in: rect, style: ["size": 9, "textAlign": alignment, "tracking": 0.3], color: theme.muted)
        }
        CanvasPaint.divider(CGRect(x: 0, y: headingTop - 9, width: bounds.width, height: 1), theme.line)
        if let selected, dirtyRect.maxY >= headingTop {
            let elapsed = detailStart.map { now - $0 }
            drawDetail(cg, elapsed: elapsed, row: 0) {
                let rect = CGRect(x: 0, y: headingTop, width: bounds.width, height: Self.headingHeight)
                CanvasPaint.label(selected.text, in: rect, style: ["size": 12, "weight": detailWeight], color: theme.ink)
            }
            drawDetails(selected.lines, dirtyRect: dirtyRect, cg: cg, elapsed: elapsed)
        }
    }

    private func drawPlot(_ cg: CGContext) {
        cg.saveGState()
        let clipLeft = left - edgeAllowance
        cg.clip(to: CGRect(x: clipLeft, y: 0, width: max(0, bounds.width - clipLeft), height: plotHeight))
        if heat { drawHeat() } else { drawBars(cg) }
        cg.restoreGState()
        if heat {
            for (row, text) in ["一", "", "三", "", "五", "", "日"].enumerated() {
                let rect = CGRect(x: 0, y: CGFloat(row) * 13 + heatInset, width: left, height: 11)
                CanvasPaint.label(text, in: rect, style: ["size": 8], color: theme.muted)
            }
        }
        if maxOffset > 0 {
            let width = max(0, bounds.width - left - edgeAllowance)
            let thumb = CGRect(x: left + width * horizontalOffset / extent, y: plotHeight + 0.5,
                               width: width * width / extent, height: 3)
            CanvasPaint.round(thumb, 1.5, theme.ink.withAlphaComponent(0.18))
        }
    }

    private func drawBars(_ cg: CGContext) {
        for (index, day) in days.enumerated() {
            let x = left + CGFloat(index) * strideX - horizontalOffset
            guard x + strideX > 0, x < bounds.width else { continue }
            if hovered == index {
                CanvasPaint.round(CGRect(x: x, y: 0, width: strideX, height: plotHeight), 3, theme.line)
            }
            let h = max(2, plotHeight * (day.value / peak))
            let rect = CGRect(x: x + 1.5, y: plotHeight - h, width: 9, height: h)
            guard let gradient, limit > 0, day.value > 0 else {
                CanvasPaint.round(rect, 2, day.color)
                continue
            }
            cg.saveGState()
            cg.addPath(CGPath(roundedRect: rect, cornerWidth: 2, cornerHeight: 2, transform: nil))
            cg.clip()
            let span = min(1_000_000, max(0.01, h * (limit / day.value)))
            cg.drawLinearGradient(gradient, start: CGPoint(x: x, y: plotHeight),
                                  end: CGPoint(x: x, y: plotHeight - span),
                                  options: [.drawsAfterEndLocation, .drawsBeforeStartLocation])
            cg.restoreGState()
        }
    }

    private func drawHeat() {
        guard let first = days.first, let last = days.last else { return }
        var hoveredCell: CGRect?
        // Keep the first and last weeks rectangular. Undated slots are never interactive.
        for slot in Array(0..<min(first.slot, 7)) + Array((last.slot + 1)..<(columns * 7)) {
            let x = left + CGFloat(slot / 7) * strideX - horizontalOffset
            let box = CGRect(x: x + 1, y: CGFloat(slot % 7) * 13 + heatInset, width: 11, height: 11)
            CanvasPaint.round(box, 2.5, theme.track)
        }
        var lastMonth = 0
        var lastColumn = -1
        for (index, day) in days.enumerated() {
            let column = day.slot / 7
            let x = left + CGFloat(column) * strideX - horizontalOffset
            if column != lastColumn {
                lastColumn = column
                if day.month != lastMonth {
                    lastMonth = day.month
                    if x >= left, x < bounds.width {
                        let label = CGRect(x: min(x, bounds.width - 18), y: heatInset + 89 + 4, width: 24, height: Self.monthLineHeight)
                        CanvasPaint.label("\(day.month)月", in: label, style: ["size": 8], color: theme.muted)
                    }
                }
            }
            guard x + strideX > left, x < bounds.width else { continue }
            let rect = CGRect(x: x + 1, y: CGFloat(day.slot % 7) * 13 + heatInset, width: 11, height: 11)
            CanvasPaint.round(rect, 2.5, day.color)
            if hovered == index { hoveredCell = rect }
        }
        if let cell = hoveredCell {
            // Paint only the outside. Filling behind a translucent cell would
            // change its shade and misrepresent that day's usage on hover.
            let ring = NSBezierPath(roundedRect: cell.insetBy(dx: -0.75, dy: -0.75),
                                    xRadius: 3.25, yRadius: 3.25)
            ring.lineWidth = 1.5
            theme.ink.setStroke()
            ring.stroke()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if !trackingAreas.contains(tracking) { addTrackingArea(tracking) }
    }

    private func hover(_ point: CGPoint) {
        let x = point.x - left + horizontalOffset
        var hit: Int?
        if point.x >= left, x >= 0, x < extent, point.y >= 0, point.y < plotHeight {
            let col = Int(x / strideX)
            let gridY = point.y - heatInset + 1
            if heat, gridY >= 0, gridY < 91 {
                let slot = col * 7 + Int(gridY / 13)
                hit = days.firstIndex { $0.slot == slot }
            } else if !heat, days.indices.contains(col) {
                hit = col
            }
        }
        guard hit != hovered else { return }
        hovered = hit
        if let hit {
            let previousHeight = preferredHeight
            selected = days[hit].detail
            refreshDetail()
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                detailStart = mediaTime()
                requestFrames()
            }
            if preferredHeight != previousHeight { onDetailResize?() }
        }
        needsDisplay = true
    }

    override func mouseMoved(with event: NSEvent) { hover(convert(event.locationInWindow, from: nil)) }
    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) { hover(CGPoint(x: -1, y: -1)) }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        grab = (p.x, horizontalOffset)
        hover(p)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let grab else { return }
        let p = convert(event.locationInWindow, from: nil)
        horizontalOffset = min(maxOffset, max(0, grab.offset + grab.x - p.x))
        hover(p)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) { grab = nil }

    override func scrollWheel(with event: NSEvent) {
        guard maxOffset > 0, abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) else {
            super.scrollWheel(with: event)
            return
        }
        horizontalOffset = min(maxOffset, max(0, horizontalOffset - event.scrollingDeltaX))
        mouseMoved(with: event)
        needsDisplay = true
    }
}
