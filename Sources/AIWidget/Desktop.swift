import AppKit

extension NSScreen {
    var displayKey: String {
        guard let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue()
        else { return localizedName }
        return CFUUIDCreateString(nil, uuid) as String
    }
}

struct Placement {
    var left: CGFloat
    var top: CGFloat
    var display: String?

    init(_ json: Object, fallback: CGPoint) {
        left = json["left"] as? CGFloat ?? fallback.x
        top = json["top"] as? CGFloat ?? fallback.y
        display = json["display"] as? String
    }

    /// Try a free column first, then put a new widget under an existing short one.
    static func available(width: CGFloat, screen: CGSize, occupied: [CGRect]) -> CGPoint {
        let gap: CGFloat = 10
        let columns = [CGFloat(24)] + occupied.map { $0.maxX + gap }.sorted()
        let rows = [CGFloat(30)] + occupied.map { $0.maxY + gap }.sorted()
        for top in rows where top + 100 <= screen.height {
            for left in columns where left + width <= screen.width {
                let frame = CGRect(x: left, y: top, width: width, height: 100)
                if !occupied.contains(where: { $0.insetBy(dx: -gap / 2, dy: -gap / 2).intersects(frame) }) {
                    return CGPoint(x: left, y: top)
                }
            }
        }
        let delta = CGFloat(occupied.count % 12) * 22
        return CGPoint(x: 24 + delta, y: 30 + delta)
    }

    func frame(size: CGSize, visible: CGRect) -> CGRect {
        let w = min(visible.width, size.width)
        let h = min(visible.height, size.height)
        let x = min(max(0, left), visible.width - w)
        let y = min(max(0, top), visible.height - h)
        return CGRect(x: visible.minX + x, y: visible.maxY - y - h, width: w, height: h)
    }
}

/// With a top-left coordinate system the viewport's origin stays at zero
/// even while AppKit is committing a new backing store at an endpoint.
private final class PanelContentView: NSView {
    override var isFlipped: Bool { true }
}

final class DesktopPanel: NSPanel {
    let canvas = WidgetCanvas()
    let viewport = NSScrollView()
    private let banner = NSTextField(wrappingLabelWithString: "")
    private var contentSizePoints = CGSize(width: 300, height: 1)
    private var scale: CGFloat = 1
    var placement: Placement
    var onMove: (() -> Void)?
    private var animation: CADisplayLink?
    private var animationStart: CFTimeInterval = 0
    private var reservedHeight: CGFloat?

    init(_ placement: Placement) {
        self.placement = placement
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isFloatingPanel = false
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        animationBehavior = .none
        acceptsMouseMovedEvents = true
        isMovableByWindowBackground = false
        viewport.drawsBackground = false
        viewport.hasVerticalScroller = true
        viewport.scrollerStyle = .overlay
        viewport.autohidesScrollers = true
        viewport.documentView = canvas
        banner.isHidden = true
        banner.drawsBackground = true
        banner.backgroundColor = .systemRed
        banner.textColor = .white
        banner.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        banner.isSelectable = true
        let container = PanelContentView(frame: .zero)
        container.autoresizesSubviews = false
        contentView = container
        container.addSubview(viewport)
        container.addSubview(banner)
        canvas.onContentHeightChange = { [weak self] height in
            guard let self, self.isVisible else { return }
            self.applyContentHeight(height)
        }
        canvas.onDrag = { [weak self] event in
            guard let self else { return }
            self.finishTransition()
            self.dragging = true
            self.performDrag(with: event)
            self.trackRelease()
        }
    }

    private var dragging = false

    // NSWindow.performDrag returns before the WindowServer finishes the drag.
    // Mouse-up may go to the server instead of the view. Poll only while dragging.
    private func trackRelease() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            if NSEvent.pressedMouseButtons & 1 != 0 {
                self.trackRelease()
            } else {
                self.dragging = false
                guard self.isVisible, let screen = self.screen else { return }
                self.savePosition(on: screen)
                self.fit()
            }
        }
    }

    func savePosition(on screen: NSScreen) {
        placement.left = frame.minX - screen.visibleFrame.minX
        placement.top = screen.visibleFrame.maxY - frame.maxY
        placement.display = screen.displayKey
        onMove?()
    }

    func present(_ tree: Object, script: WidgetScript, dark: Bool, interactive: Bool = false,
                 clickedID: String? = nil) {
        let m = script.manifest
        let animate = (interactive || canvas.isTransitioning) && isVisible && !dragging
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let h = canvas.update(tree, width: m.width, directory: script.directory, dark: dark,
                              animated: animate, clickedID: clickedID)
        contentSizePoints.width = m.width
        scale = m.scale
        banner.isHidden = true
        applyContentHeight(h)
    }

    private func applyContentHeight(_ height: CGFloat) {
        animation?.invalidate()
        animation = nil
        contentSizePoints.height = max(1, min(24000, height))
        // Allocate the taller endpoint once. Reversing the transition reuses
        // that surface until the last frame, including rapid pointer changes.
        reservedHeight = canvas.destinationHeight.map {
            min(24000, max(reservedHeight ?? 0, contentSizePoints.height, $0))
        }
        fit()
        invalidateShadow()
        if canvas.isTransitioning, let screen {
            animationStart = CACurrentMediaTime()
            let link = screen.displayLink(target: self, selector: #selector(advance(_:)))
            animation = link
            link.add(to: .main, forMode: .common)
        } else {
            finishTransition()
        }
    }

    // Match the original 300 ms CSS ease curve, using elapsed time even on dropped frames.
    static func ease(_ fraction: CGFloat) -> CGFloat {
        if fraction <= 0 { return 0 }
        if fraction >= 1 { return 1 }
        var lo: CGFloat = 0, hi: CGFloat = 1
        for _ in 0..<15 {
            let t = (lo + hi) / 2
            let x = 0.75 * t * (1 - t) + t * t * t
            if x < fraction { lo = t } else { hi = t }
        }
        let t = (lo + hi) / 2
        return 0.3 * t * (1 - t) * (1 - t) + 3 * t * t * (1 - t) + t * t * t
    }

    @objc private func advance(_ link: CADisplayLink) {
        guard link === animation else { return }
        let t = (link.targetTimestamp - animationStart) / 0.30
        if t >= 1 || !isVisible || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            finishTransition()
            return
        }
        contentSizePoints.height = canvas.animate(to: Self.ease(t), width: contentSizePoints.width)
        fit()
    }

    func finishTransition() {
        animation?.invalidate()
        animation = nil
        reservedHeight = nil
        guard canvas.isTransitioning else { return }
        contentSizePoints.height = canvas.animate(to: 1, width: contentSizePoints.width)
        if isVisible { fit(); invalidateShadow() }
    }

    func report(_ message: String) {
        finishTransition()
        banner.stringValue = message
        banner.toolTip = message
        banner.isHidden = false
        fit()
    }

    func fit() {
        let screens = NSScreen.screens
        guard let screen = screens.first(where: { $0.displayKey == placement.display }) ?? screens.first else { return }
        guard !dragging else { return }
        let bounds = screen.visibleFrame
        let actualScale = min(scale, bounds.width / contentSizePoints.width)
        let errorHeight: CGFloat = banner.isHidden ? 0 : 48
        let visibleHeight = ceil(contentSizePoints.height * actualScale)
        let drawingHeight = ceil((reservedHeight ?? contentSizePoints.height) * actualScale)
        let size = CGSize(width: ceil(contentSizePoints.width * actualScale),
                          height: drawingHeight + errorHeight)
        // Anchor expansion at the saved top edge. Use the viewport when the lower
        // edge meets the Dock instead of moving the title away from the pointer.
        let available = max(min(240, bounds.height), bounds.height - max(0, placement.top))
        let next = placement.frame(size: CGSize(width: size.width, height: min(size.height, available)), visible: bounds)
        let offset = viewport.contentView.bounds.minY
        // Resize the window at the endpoints only. Changing its backing surface
        // on every display tick lets the compositor briefly show the wrong crop.
        let resizing = next != frame
        if resizing { setFrame(next, display: false) }
        banner.frame = CGRect(x: 0, y: 0, width: next.width, height: errorHeight)
        let viewportHeight = min(visibleHeight, max(0, next.height - errorHeight))
        let clipFrame = CGRect(x: 0, y: errorHeight,
                               width: next.width, height: viewportHeight)
        if viewport.frame != clipFrame { viewport.frame = clipFrame }
        // AppKit rounds the window to whole points. Put the rounding remainder
        // outside the logical layout on BOTH axes to keep a uniform 0.85 transform.
        let drawingSize = CGSize(width: next.width, height: drawingHeight)
        let logicalSize = CGSize(width: drawingSize.width / actualScale, height: drawingSize.height / actualScale)
        if canvas.frame.size != drawingSize || canvas.bounds.size != logicalSize {
            canvas.frame = CGRect(origin: .zero, size: drawingSize)
            canvas.bounds = CGRect(origin: .zero, size: logicalSize)
        }
        let clamped = min(max(0, offset), max(0, visibleHeight - viewportHeight))
        if viewport.contentView.bounds.minY != clamped {
            viewport.contentView.scroll(to: CGPoint(x: 0, y: clamped))
            viewport.reflectScrolledClipView(viewport.contentView)
        }
        if resizing { displayIfNeeded() }
        if !isVisible { orderFrontRegardless() }
    }
}
