import AppKit

/// A widget is painted in one pass. Only interactive controls and scroll areas own AppKit views.
final class WidgetCanvas: NSView {
    var onEvent: ((String) -> Void)?
    var onDrag: ((NSEvent) -> Void)?
    var onContentHeightChange: ((CGFloat) -> Void)?
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onDrag?(event) }

    private var theme = CanvasTheme(dark: false)
    private var elements: [CanvasElement] = []
    private var controls: [String: NSView] = [:]
    private var sections: [String: DisclosureClip] = [:]
    private var layoutRoot: CanvasElement?
    private var transition: CanvasElement?
    private var selectedMode: String?
    private var tips: [NSView.ToolTipTag: String] = [:]

    @discardableResult
    func update(_ tree: Object, width: CGFloat, directory: URL, dark: Bool, animated: Bool = false,
                clickedID: String? = nil) -> CGFloat {
        let root = CanvasElement(tree, directory: directory)
        transition = nil
        render(root, width: width, dark: dark, animated: animated, clickedID: clickedID)
        return root.node["hidden"] as? Bool == true ? 0 : root.size.height
    }

    var isTransitioning: Bool { transition != nil }
    var destinationHeight: CGFloat? { transition?.naturalHeight }

    /// Reflow only the affected columns. Charts and fonts are prepared once, never per frame.
    @discardableResult
    func animate(to progress: CGFloat, width: CGFloat) -> CGFloat {
        guard let root = transition else { return bounds.height }
        root.interpolate(progress)
        placeControls(root, width: width)
        if progress >= 1 {
            transition = nil
            replaceToolTips()
        }
        return root.size.height
    }

    private func placeControls(_ root: CanvasElement, width: CGFloat) {
        root.place(in: CGRect(x: 0, y: 0, width: width, height: root.size.height)) { item in
            if let view = item.control {
                let frame = item.controlFrame
                if frame != view.frame { view.frame = frame }
            }
            item.clip?.setExtent(item)
        }
        needsDisplay = true
    }

    // A hover changes only the selected chart's natural height. Keep the existing
    // NSViews, daily selection and horizontal offset while moving the rows below.
    private func detailResized() {
        guard let root = layoutRoot else { return }
        let animate = window is DesktopPanel && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        reflow(root, width: root.rect.width, animated: animate)
        onContentHeightChange?(root.size.height)
    }

    private func replaceToolTips() {
        removeAllToolTips()
        tips.removeAll()
        for item in elements {
            if let text = item.node["tooltip"] as? String {
                tips[addToolTip(item.rect, owner: self, userData: nil)] = text
            }
        }
    }

    private func render(_ root: CanvasElement, width: CGFloat, dark: Bool, animated: Bool = false,
                        clickedID: String? = nil) {
        layoutRoot = root
        theme = CanvasTheme(dark: dark)
        elements.removeAll(keepingCapacity: true)
        let oldMode = selectedMode
        let previousCharts = controls.values.compactMap { $0 as? CanvasChart }
        let previousDetail = previousCharts.count == 1 ? previousCharts[0].selected : nil
        selectedMode = nil
        var old = controls
        var oldSections = sections
        sections.removeAll(keepingCapacity: true)
        controls.removeAll(keepingCapacity: true)
        root.place(in: CGRect(x: 0, y: 0, width: width, height: root.size.height)) { element in
            let node = element.node
            let id = node["id"] as? String ?? "anonymous.\(elements.count)"
            let key = element.type + (node["id"] == nil ? "#auto:" : "#id:") + id
            let rect = element.rect
            let tip = node["tooltip"] as? String
            if element.isSection {
                let previous = oldSections.removeValue(forKey: id)
                let clip = previous ?? DisclosureClip()
                element.clip = clip
                if let body = element.body {
                    let canvas = clip.document
                    canvas.onEvent = onEvent
                    canvas.onDrag = onDrag
                    canvas.frame = CGRect(x: 0, y: element.gap, width: element.contentRect.width, height: body.size.height)
                    canvas.onContentHeightChange = { [weak self, weak canvas, weak element] height in
                        guard let element, element.body != nil, let canvas else { return }
                        canvas.frame.size.height = height
                        self?.detailResized()
                    }
                    canvas.render(body, width: canvas.frame.width, dark: dark, animated: animated, clickedID: clickedID)
                    canvas.frame.size.height = body.size.height
                } else {
                    (clip.subviews.first as? WidgetCanvas)?.onContentHeightChange = nil
                }
                if clip.superview == nil { addSubview(clip) }
                sections[id] = clip
                if previous == nil { clip.setExtent(element) }
            }
            let view: NSView
            switch element.type {
            case "button":
                if node["selected"] as? Bool == true { selectedMode = id }
                let button = old.removeValue(forKey: key) as? CanvasButton ?? CanvasButton()
                button.frame = rect
                button.configure(node, theme: theme, animated: animated)
                button.target = self
                button.action = #selector(self.clicked)
                view = button
            case "barChart", "heatmap":
                let chart = old.removeValue(forKey: key) as? CanvasChart ?? CanvasChart()
                chart.frame = element.controlFrame
                chart.onDetailResize = { [weak self] in self?.detailResized() }
                chart.configure(node, theme: self.theme)
                view = chart
            case "scroll":
                elements.append(element)
                let scroll = old.removeValue(forKey: key) as? CanvasScrollView ?? CanvasScrollView()
                let canvas = scroll.documentView as? WidgetCanvas ?? WidgetCanvas()
                let content = element.contentRect
                scroll.frame = content
                scroll.drawsBackground = false
                scroll.hasVerticalScroller = true
                scroll.scrollerStyle = .overlay
                scroll.autohidesScrollers = true
                canvas.onEvent = onEvent
                canvas.onDrag = onDrag
                canvas.onContentHeightChange = { [weak canvas] height in canvas?.frame.size.height = height }
                if let document = element.children.first {
                    canvas.frame.size = CGSize(width: content.width, height: document.size.height)
                    canvas.render(document, width: content.width, dark: dark, animated: animated, clickedID: clickedID)
                    canvas.frame.size.height = document.size.height
                }
                if scroll.documentView !== canvas { scroll.documentView = canvas }
                view = scroll
            default:
                elements.append(element)
                return
            }
            if let tip { view.toolTip = tip }
            if view.superview == nil { addSubview(view) }
            view.identifier = NSUserInterfaceItemIdentifier(id)
            controls[key] = view
            element.control = view
        }
        for view in old.values { view.removeFromSuperview() }
        for clip in oldSections.values { clip.removeFromSuperview() }
        // Each disclosure owns a separate canvas. Only the explicitly selected
        // segment replays the plot transition, including a second click on it.
        if let oldMode, let selectedMode, oldMode != selectedMode || clickedID == selectedMode {
            let plots = controls.values.compactMap { $0 as? CanvasChart }
            for chart in plots {
                chart.changeMode(keeping: plots.count == 1 ? previousDetail : nil, animated: animated)
            }
        }
        reflow(root, width: width, animated: animated)
    }

    // A reused chart may still point at an older day than the initial measurement.
    private func reflow(_ root: CanvasElement, width: CGFloat, animated: Bool) {
        let moving = root.measureControls(animated: animated)
        transition = moving ? root : nil
        if moving { root.interpolate(0) }
        placeControls(root, width: width)
        if moving {
            removeAllToolTips()
            tips.removeAll()
        } else {
            replaceToolTips()
        }
    }

    @objc private func clicked(_ sender: NSButton) {
        if let id = sender.identifier?.rawValue { onEvent?(id) }
    }

    @objc func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
                    userData: UnsafeMutableRawPointer?) -> String { tips[tag] ?? "" }

    override func draw(_ dirtyRect: NSRect) {
        for element in elements where element.rect.intersects(dirtyRect) {
            element.draw(theme: theme)
        }
    }
}

/// Keep the full-size chart under a growing clip, including while reversing a collapse.
private final class DisclosureClip: NSView {
    override var isFlipped: Bool { true }
    var document: WidgetCanvas {
        if let existing = subviews.first as? WidgetCanvas { return existing }
        let canvas = WidgetCanvas()
        addSubview(canvas)
        clipsToBounds = true
        return canvas
    }

    func setExtent(_ section: CanvasElement) {
        let height = section.visibleHeight
        let content = section.contentRect
        let next = CGRect(x: content.minX, y: content.maxY - height, width: content.width, height: height)
        if next != frame { frame = next }
        isHidden = height <= 0
        if isHidden && section.body == nil { subviews.first?.removeFromSuperview() }
    }
}

/// The viewport and all nested documents use flipped coordinates. At either edge,
/// let the enclosing chart or viewport handle the gesture instead of rubber-banding.
final class CanvasScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        guard let document = documentView, let parent = superview else {
            super.scrollWheel(with: event)
            return
        }
        let visible = contentView.bounds
        let dy = event.scrollingDeltaY
        // AppKit rounds the clip origin to backing pixels when the whole canvas is scaled.
        let pixel = abs(convertFromBacking(CGSize(width: 1, height: 1)).height)
        let atStart = dy > 0 && visible.minY <= document.frame.minY + pixel
        let atEnd = dy < 0 && visible.maxY >= document.frame.maxY - pixel
        if visible.height >= document.frame.height || atStart || atEnd || abs(event.scrollingDeltaX) > abs(dy) {
            parent.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }
}

/// Intrinsic measurement is bottom-up. Only after measuring the siblings can a row divide
/// the available space between flexible children without squeezing the fixed controls.
private final class CanvasElement {
    let node: Object
    let type: String
    let children: [CanvasElement]
    private var measuredSize: CGSize
    var naturalHeight: CGFloat { measuredSize.height }
    var size: CGSize { CGSize(width: measuredSize.width, height: measuredSize.height + offset) }
    let isSection: Bool
    let body: CanvasElement?
    weak var clip: DisclosureClip?
    weak var control: NSView?
    var startHeight: CGFloat?
    private var offset: CGFloat = 0
    var bodyHeight: CGFloat { body.map { $0.size.height + gap } ?? 0 }
    var visibleHeight: CGFloat { isSection ? max(0, bodyHeight + offset) : 0 }

    /// Child canvases have already measured their documents. Only revisit the
    /// structural containers here, never the points of other charts.
    func measureControls(animated: Bool) -> Bool {
        offset = 0
        startHeight = nil
        if let chart = control as? CanvasChart {
            measuredSize.height = chart.preferredHeight
            return false
        }
        guard ["column", "row", "stack"].contains(type) else { return false }
        var moving = false
        for child in children {
            if child.measureControls(animated: animated && type == "column") { moving = true }
        }
        if node["height"] == nil {
            let heights = children.map { $0.size.height }
            let spacing = gap * CGFloat(max(0, children.count - 1))
            let height = type == "column" ? heights.reduce(0, +) + spacing : heights.max() ?? 0
            measuredSize.height = height + padding.height * 2 + bodyHeight
        }
        if animated, let clip, clip.frame.height != bodyHeight {
            startHeight = clip.frame.height
            moving = true
        }
        return moving
    }

    @discardableResult
    func interpolate(_ progress: CGFloat) -> CGFloat {
        guard type == "column" else { return 0 }
        let adjustment: CGFloat
        if let startHeight {
            adjustment = (startHeight - bodyHeight) * (1 - progress)
        } else {
            adjustment = children.reduce(0) { $0 + $1.interpolate(progress) }
        }
        offset = adjustment
        return adjustment
    }

    let image: NSImage?
    let gap: CGFloat
    let flex: CGFloat
    let padding: CGSize
    var rect = CGRect.zero
    // Give the last entering row room to paint below its final baseline.
    // This uses only the existing gap, not additional layout height.
    private var paintBelow: CGFloat = 0
    var controlFrame: CGRect {
        if type == "scroll" { return contentRect }
        return CGRect(origin: rect.origin, size: CGSize(width: rect.width, height: rect.height + paintBelow))
    }
    var contentRect: CGRect {
        rect.insetBy(dx: min(padding.width, rect.width / 2), dy: min(padding.height, rect.height / 2))
    }

    init(_ node: Object, directory: URL) {
        self.node = node
        type = node["type"] as? String ?? ""
        gap = node.scalar("gap")
        flex = node.scalar("flex", type == "spacer" && node["width"] == nil && node["height"] == nil ? 1 : 0)
        padding = node.inset
        image = type == "image" ? Self.loadImage(node["src"] as? String, directory: directory) : nil
        var items = node["children"] as? [Object] ?? []
        // An identified column can declare a disclosure header. Separate its body
        // so the fixed header, padding and neighboring controls never get scaled.
        if type == "column", node["id"] is String, let index = items.firstIndex(where: {
            $0["type"] as? String == "button" && $0["disclosure"] is Bool
        }) {
            isSection = true
            let tail = Array(items.dropFirst(index + 1))
            if items[index]["disclosure"] as? Bool == true, !tail.isEmpty {
                body = CanvasElement(["type": "column", "gap": gap, "children": tail], directory: directory)
            } else { body = nil }
            items = Array(items.prefix(index + 1))
        } else {
            isSection = false
            body = nil
        }
        if type == "scroll" {
            let doc: Object = ["type": "column", "gap": gap, "children": items, "align": node["align"] ?? "start"]
            children = [CanvasElement(doc, directory: directory)]
        } else {
            children = items.filter { $0["hidden"] as? Bool != true }.map { CanvasElement($0, directory: directory) }
        }
        let widths = children.map { $0.size.width }
        let heights = children.map { $0.size.height }
        let spaces = gap * CGFloat(max(0, children.count - 1))
        var width = widths.max() ?? 0
        var height = heights.max() ?? 0
        switch type {
        case "row": width = widths.reduce(0, +) + spaces
        case "column": height = heights.reduce(0, +) + spaces
        case "text", "button":
            let text = node["text"] as? String ?? ""
            let font = node.canvasFont
            let value = CanvasPaint.styledText(text, style: node, color: .black)
            let line = CTLineCreateWithAttributedString(value)
            width = ceil(CTLineGetTypographicBounds(line, nil, nil, nil) * 64) / 64
            height = ceil(font.pointSize * 1.25)
        case "image":
            if let image {
                height = node.scalar("height", image.size.height)
                width = height * image.size.width / image.size.height
            }
        case "progress": height = 8
        case "barChart", "heatmap": height = CanvasChart.measuredHeight(node)
        default: break
        }
        if let body {
            width = max(width, body.size.width)
            height += gap + body.size.height
        }
        width = node.scalar("width", width + 2 * padding.width)
        if type != "barChart", type != "heatmap" { height = node.scalar("height", height + 2 * padding.height) }
        measuredSize = CGSize(width: max(0, width), height: max(0, height))
    }

    // Keep decoded art across relative-time ticks. A file edit changes the cache key.
    private static let images: NSCache<NSData, NSImage> = {
        let result = NSCache<NSData, NSImage>()
        result.countLimit = 16
        result.totalCostLimit = 8 * 1024 * 1024
        return result
    }()

    private static func loadImage(_ name: String?, directory: URL) -> NSImage? {
        guard let name, let file = try? Files.local(name, in: directory, maxBytes: 4_194_304),
              let data = try? Data(contentsOf: file) else { return nil }
        if let cached = images.object(forKey: data as NSData) { return cached }
        switch file.pathExtension.lowercased() {
        case "svg":
            // Admit self-contained vector primitives only. No entities, CSS, imports or links.
            guard let source = String(data: data, encoding: .utf8), source.hasPrefix("<svg"),
                  source.range(of: #"(?i)<!|<\?|&|href|url\s*\(|style|script|<image|foreignObject"#,
                               options: .regularExpression) == nil else { return nil }
        case "png", "jpeg", "jpg":
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let kind = CGImageSourceGetType(source) as String?, ["public.jpeg", "public.png"].contains(kind),
                  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? Object,
                  let w = props[kCGImagePropertyPixelWidth as String] as? Int,
                  let h = props[kCGImagePropertyPixelHeight as String] as? Int,
                  w <= 4096, h <= 4096 else { return nil }
        default: return nil
        }
        guard let image = NSImage(data: data), (1...4096).contains(image.size.width),
              (1...4096).contains(image.size.height) else { return nil }
        images.setObject(image, forKey: data as NSData,
                         cost: data.count + Int(image.size.width * image.size.height) * 4)
        return image
    }

    func place(in rect: CGRect, emit: (CanvasElement) -> Void) {
        guard node["hidden"] as? Bool != true, !rect.isEmpty else { return }
        self.rect = rect
        emit(self)
        guard type == "row" || type == "column" || type == "stack" else { return }
        let row = type == "row"
        let stack = type == "stack"
        let area = contentRect
        let align = node["align"] as? String ?? "start"
        let space = (row ? area.width : area.height - visibleHeight) - gap * CGFloat(max(0, children.count - 1))
        let units = children.reduce(0) { $0 + $1.flex }
        let fixed = children.filter { $0.flex == 0 }.reduce(CGFloat.zero) {
            $0 + (row ? $1.size.width : $1.size.height)
        }
        let share = units > 0 ? max(0, space - fixed) / units : 0
        // A floating-point remainder in an animating column must never shrink its fixed rows.
        let scale = !stack && fixed - space > 0.0001 && fixed > 0 ? max(0, space / fixed) : 1
        var origin = area.origin
        for (index, child) in children.enumerated() {
            if type == "column", child.type == "barChart" || child.type == "heatmap",
               children.indices.contains(index + 1) {
                let next = children[index + 1]
                let spacer = next.type == "spacer" && next.flex == 0 ? next.size.height * scale : 0
                child.paintBelow = min(CanvasChart.detailTravel, gap + spacer)
            }
            let alignment = child.node["alignSelf"] as? String ?? align
            let fraction: CGFloat = alignment == "center" ? 0.5 : alignment == "end" ? 1 : 0
            var size = child.size
            if row {
                size.width = child.flex > 0 ? share * child.flex : size.width * scale
                origin.y = area.minY + fraction * (area.height - size.height)
            } else {
                size.width = child.node["width"] == nil ? area.width : min(area.width, size.width)
                origin.x = area.minX + fraction * (area.width - size.width)
                if stack {
                    origin.y = area.minY + fraction * (area.height - size.height)
                } else if child.flex > 0 {
                    size.height = share * child.flex
                } else {
                    size.height *= scale
                }
            }
            child.place(in: CGRect(origin: origin, size: size), emit: emit)
            if row { origin.x += size.width + gap }
            else if !stack { origin.y += size.height + gap }
        }
    }

    func draw(theme: CanvasTheme) {
        let color = node.tint("color", theme.ink)
        let radius = node.scalar("radius")
        if node["background"] != nil { CanvasPaint.round(rect, radius, node.tint("background", .clear)) }
        let box = contentRect
        switch type {
        case "text":
            CanvasPaint.label(node["text"] as? String ?? "", in: box, style: node, color: color)
        case "progress":
            CanvasPaint.progress(node, in: box, theme: theme)
        case "image":
            guard let image else { return }
            let scale = min(box.width / image.size.width, box.height / image.size.height)
            let w = scale * image.size.width
            let h = scale * image.size.height
            let target = CGRect(x: box.midX - w / 2, y: box.midY - h / 2, width: w, height: h)
            image.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        case "shape":
            switch node["shape"] as? String {
            case "divider": CanvasPaint.divider(box, color)
            case "triangle":
                let path = NSBezierPath()
                path.move(to: CGPoint(x: box.midX, y: box.minY))
                path.line(to: CGPoint(x: box.maxX, y: box.maxY))
                path.line(to: CGPoint(x: box.minX, y: box.maxY))
                path.close()
                color.setFill()
                path.fill()
            default: CanvasPaint.round(box, radius, color)
            }
        default: break
        }
    }
}

private final class CanvasButton: NSButton {
    private var style: Object = [:]
    private var theme = CanvasTheme(dark: false)
    private var inside = false {
        didSet {
            arrow?.fillColor = foreground.cgColor
            needsDisplay = true
        }
    }
    private var foreground: NSColor {
        let ink = style.tint("color", theme.ink)
        return (inside || isHighlighted) && style["selected"] as? Bool != true ? style.tint("hoverColor", ink) : ink
    }
    private var arrow: CAShapeLayer?
    private lazy var tracking = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited],
                                               owner: self, userInfo: nil)
    private let spinner = CAShapeLayer()
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    func configure(_ style: Object, theme: CanvasTheme, animated: Bool) {
        let previous = self.style["disclosure"] as? Bool
        let oldSelection = self.style["selected"] as? Bool
        if let selected = style["selected"] as? Bool {
            wantsLayer = true
            if animated, let oldSelection, selected != oldSelection {
                transitionColors()
            }
        }
        self.style = style
        self.theme = theme
        isBordered = false
        title = style["text"] as? String ?? ""
        toolTip = style["tooltip"] as? String
        setAccessibilityLabel(toolTip ?? title)
        updateArrow(from: previous)
        needsDisplay = true
        if style["spin"] as? Bool == true, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            wantsLayer = true
            let side = min(bounds.width, bounds.height) * 0.56
            spinner.bounds = CGRect(x: 0, y: 0, width: side, height: side)
            spinner.position = CGPoint(x: bounds.midX, y: bounds.midY)
            spinner.path = CGPath(ellipseIn: spinner.bounds, transform: nil)
            spinner.fillColor = nil
            spinner.lineWidth = 1.5
            spinner.lineCap = .round
            spinner.strokeColor = style.tint("color", theme.ink).cgColor
            spinner.strokeEnd = 0.76
            if spinner.superlayer == nil {
                layer?.addSublayer(spinner)
                let rotation = CABasicAnimation(keyPath: "transform.rotation.z")
                rotation.byValue = 2 * Double.pi
                rotation.duration = 0.8
                rotation.repeatCount = .infinity
                spinner.add(rotation, forKey: "spin")
            }
        } else {
            spinner.removeAllAnimations()
            spinner.removeFromSuperlayer()
        }
    }

    private func updateArrow(from previous: Bool?) {
        guard let expanded = style["disclosure"] as? Bool else {
            arrow?.removeFromSuperlayer()
            arrow = nil
            return
        }
        wantsLayer = true
        let triangle = arrow ?? CAShapeLayer()
        if arrow == nil {
            let path = CGMutablePath()
            // Match the compact ink bounds of the original 15 pt disclosure glyph.
            path.move(to: CGPoint(x: 1.5, y: 1.9))
            path.addQuadCurve(to: CGPoint(x: 2.4, y: 1.4), control: CGPoint(x: 1.5, y: 0.95))
            path.addLine(to: CGPoint(x: 6.4, y: 3.45))
            path.addQuadCurve(to: CGPoint(x: 6.4, y: 4.55), control: CGPoint(x: 7.35, y: 4))
            path.addLine(to: CGPoint(x: 2.4, y: 6.6))
            path.addQuadCurve(to: CGPoint(x: 1.5, y: 6.1), control: CGPoint(x: 1.5, y: 7.05))
            path.closeSubpath()
            triangle.path = path
            triangle.bounds = CGRect(x: 0, y: 0, width: 8, height: 8)
            triangle.actions = ["fillColor": NSNull(), "position": NSNull(), "transform": NSNull()]
            layer?.addSublayer(triangle)
            arrow = triangle
        }
        triangle.position = CGPoint(x: bounds.maxX - style.inset.width - 5, y: bounds.midY)
        triangle.fillColor = foreground.cgColor
        let target: CGFloat = expanded ? .pi / 2 : 0
        let current = (triangle.presentation() ?? triangle).transform
        triangle.transform = CATransform3DMakeRotation(target, 0, 0, 1)
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            triangle.removeAnimation(forKey: "turn")
        } else if let previous, previous != expanded {
            // Reversing a still-moving arrow starts at its on-screen angle.
            let turn = CABasicAnimation(keyPath: "transform.rotation.z")
            turn.fromValue = atan2(current.m12, current.m11)
            turn.toValue = target
            turn.duration = 0.25
            turn.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.1, 0.25, 1)
            triangle.add(turn, forKey: "turn")
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // inVisibleRect follows layout and scrolling without recreating the tracking area.
        if !trackingAreas.contains(tracking) { addTrackingArea(tracking) }
    }

    private func transitionColors() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = 0.15
        fade.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.1, 0.25, 1)
        layer?.add(fade, forKey: "modeColors")
    }

    override func mouseEntered(with event: NSEvent) {
        if style["selected"] as? Bool == false { transitionColors() }
        inside = true
    }

    override func mouseExited(with event: NSEvent) {
        if style["selected"] as? Bool == false { transitionColors() }
        inside = false
    }

    override func draw(_ dirtyRect: NSRect) {
        let background = style.tint("background", .clear)
        let radius = style.scalar("radius", 4)
        CanvasPaint.round(bounds, radius, background)
        if (isHighlighted || inside) && style["hoverColor"] == nil {
            CanvasPaint.round(bounds, radius, theme.ink.withAlphaComponent(isHighlighted ? 0.18 : 0.06))
        }
        guard spinner.superlayer == nil else { return }
        let padding = style.inset
        var box = bounds.insetBy(dx: padding.width, dy: padding.height)
        let ink = foreground
        if arrow != nil {
            box.size.width -= 18
        } else if let text = style["trailingText"] as? String {
            CanvasPaint.label(text, in: box, style: ["size": 15, "bold": true, "textAlign": "right"], color: ink)
            box.size.width -= 18
        }
        CanvasPaint.label(title, in: box, style: style, color: ink,
                          underline: inside && style["hoverUnderline"] as? Bool == true)
    }
}
