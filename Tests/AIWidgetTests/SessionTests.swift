import AppKit
import XCTest
@testable import AIWidget

private extension NSView {
    var descendants: [NSView] { subviews.flatMap { [$0] + $0.descendants } }
}

final class SessionTests: XCTestCase {
    private func temp() throws -> URL {
        let url = Files.fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Files.create(url)
        addTeardownBlock { try? Files.fm.removeItem(at: url) }
        return url
    }

    @MainActor
    private func waitFor(_ ready: () -> Bool, file: StaticString = #filePath, line: UInt = #line) {
        let end = Date().addingTimeInterval(4)
        while !ready() && Date() < end {
            RunLoop.current.run(until: Date().addingTimeInterval(0.015))
        }
        XCTAssertTrue(ready(), file: file, line: line)
    }

    @MainActor
    private func start(_ script: WidgetScript, home: URL, sample: Bool = true) -> WidgetSession {
        _ = NSApplication.shared
        let session = WidgetSession(script, home: home, sample: sample, fallback: CGPoint(x: 80, y: 40))
        session.executableURL = binary
        session.panel.alphaValue = 0
        return session
    }

    @MainActor
    func testNativeCardsButtonsModesScrollAndRelaunch() throws {
        for name in ["traffic", "ai"] {
            let home = try temp()
            let script = try WidgetScript(directory: project.appendingPathComponent("Widgets/" + name))
            let widget = start(script, home: home)
            widget.tick()
            waitFor { widget.lastTree != nil }
            XCTAssertNil(widget.issue)
            XCTAssertEqual(widget.panel.frame.width, 303, accuracy: 1)
            let canvas = widget.panel.canvas
            let cards = name == "ai" ? ["claude", "chatgpt", "gemini"] : ["justmysocket", "bandwagonhost", "equaldcdn"]
            for id in cards {
                let button = try XCTUnwrap(canvas.descendants.first { $0.identifier?.rawValue == "toggle." + id } as? NSButton)
                button.performClick(nil)
                waitFor { canvas.descendants.contains { $0.identifier?.rawValue == "barChart." + id } }
                let heat = try XCTUnwrap(canvas.descendants.first { $0.identifier?.rawValue == "heat." + id } as? NSButton)
                heat.performClick(nil)
                waitFor { canvas.descendants.contains { $0.identifier?.rawValue == "heatmap." + id } }
            }
            XCTAssertEqual(canvas.descendants.filter { $0 is CanvasChart }.count, 3)
            for screen in NSScreen.screens {
                widget.panel.placement.display = screen.displayKey
                widget.panel.fit()
                XCTAssertEqual(widget.panel.screen?.displayKey, screen.displayKey)
                XCTAssertTrue(screen.visibleFrame.insetBy(dx: -1, dy: -1).contains(widget.panel.frame))
            }
            widget.darkOverride = true
            widget.render()
            waitFor { widget.lastTree?["background"] as? String == "#1C1C1E" }
            XCTAssertNil(widget.issue)
            widget.panel.placement.left = 175
            widget.close()
            let second = start(script, home: home)
            defer { second.close() }
            second.tick()
            waitFor { second.lastTree != nil }
            XCTAssertEqual(second.panel.placement.left, 175)
            XCTAssertEqual(second.panel.canvas.descendants.filter { $0 is CanvasChart }.count, 3)
            XCTAssertEqual(second.panel.placement.display, NSScreen.screens.last?.displayKey)
        }
    }

    @MainActor
    func testHotSavePreservesLastGoodFrameAndState() throws {
        let home = try temp()
        let dir = home.appendingPathComponent("focus")
        try Files.fm.copyItem(at: project.appendingPathComponent("Examples/focus"), to: dir)
        let file = dir.appendingPathComponent("index.js")
        let widget = start(try WidgetScript(directory: dir), home: home)
        defer { widget.close() }
        widget.tick()
        waitFor { widget.lastTree != nil }
        let btn = try XCTUnwrap(widget.panel.canvas.descendants.first { $0.identifier?.rawValue == "advance" } as? NSButton)
        btn.performClick(nil)
        waitFor { widget.state["done"] as? Int == 1 }
        let old = widget.lastTree?["background"] as? String
        let watcher = ScriptWatcher()
        func monitor() {
            watcher.watch([file, dir]) {
                if let script = try? WidgetScript(directory: dir) { widget.reload(script) }
            }
        }
        monitor()
        try "function render() {\n throw new Error('broken') }".write(to: file, atomically: true, encoding: .utf8)
        waitFor { widget.issue?.contains("index.js:2") == true }
        XCTAssertEqual(widget.lastTree?["background"] as? String, old)
        XCTAssertTrue(widget.panel.canvas.descendants.contains(btn))
        monitor()
        let improved = """
        function render(d,s,c) { return {type:"button", text:String(s.done), id:"plus", background:"#ABCC99"} }
        function onEvent(e,s) { return {state:{done:s.done+2}} }
        """
        try improved.write(to: file, atomically: false, encoding: .utf8)
        waitFor { widget.lastTree?["background"] as? String == "#ABCC99" }
        XCTAssertNil(widget.issue)
        XCTAssertEqual(widget.lastTree?["text"] as? String, "1")
        widget.click("plus")
        waitFor { widget.state["done"] as? Int == 3 }
        withExtendedLifetime(watcher) {}
    }

    @MainActor
    func testPermissionSingleFlightCancellationAndWake() throws {
        let home = try temp()
        let dir = home.appendingPathComponent("count")
        try Files.create(dir)
        // This synthetic command writes only to the temporary widget directory.
        let command = #"echo x >> starts; /bin/sleep 0.25; echo '{"status":"ready"}'"#
        let manifest: Object = [
            "id": "count", "name": "Count", "version": "1", "apiVersion": 1,
            "entry": "index.js", "width": 280, "scale": 1, "refreshSeconds": 900,
            "sources": [["id": "counter", "program": "/bin/sh", "arguments": ["-c", command]] as Object],
            "actions": ["refresh", "cancel"]
        ]
        try Files.save(manifest, at: dir.appendingPathComponent("manifest.json"))
        let source = """
        function render(d,s,c) { return {type:"button", id:"refresh", text:c.error || d.status || "pending"} }
        function onEvent(e,s) { return {state:s, action:{type:e.id, source:"counter"}} }
        """
        try source.write(to: dir.appendingPathComponent("index.js"), atomically: true, encoding: .utf8)
        let widget = start(try WidgetScript(directory: dir), home: home, sample: false)
        defer { widget.close() }
        var allow = false
        var prompts = 0
        widget.requestPermission = { c, _ in
            prompts += 1
            XCTAssertEqual(c.arguments, ["-c", command])
            XCTAssertEqual(c.directory.path, dir.path)
            return allow
        }
        widget.tick()
        waitFor { widget.issue == "未授权采集命令" }
        let marker = dir.appendingPathComponent("starts")
        XCTAssertFalse(Files.fm.fileExists(atPath: marker.path))
        allow = true
        for _ in 0..<20 { widget.click("refresh") }
        waitFor { widget.busy && Files.fm.fileExists(atPath: marker.path) }
        widget.cancel()
        XCTAssertFalse(widget.busy)
        XCTAssertEqual(widget.issue, "已取消")
        widget.refresh(manual: true)
        for _ in 0..<20 { widget.refresh(manual: true) }
        waitFor { widget.lastTree?["text"] as? String == "ready" && !widget.busy }
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "x\nx\n")
        widget.tick(now: Date().addingTimeInterval(901))
        waitFor { !widget.busy }
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "x\nx\nx\n")
        XCTAssertEqual(prompts, 2)
        widget.click("refresh")
        widget.hidden = true
        widget.tick(now: .distantFuture)
        XCTAssertFalse(widget.busy)
        XCTAssertFalse(widget.panel.isVisible)
    }
}
