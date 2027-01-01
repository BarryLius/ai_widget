import AppKit
import XCTest
@testable import AIWidget

let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
let binary = Bundle(for: ProtocolTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("AIWidget")

final class ProtocolTests: XCTestCase {
    func testActionsAndSourcePermissions() throws {
        let ai = try WidgetScript(directory: project.appendingPathComponent("Widgets/ai")).manifest
        XCTAssertEqual(try ai.action(["type": "refresh", "source": "ai"]), .refresh("ai"))
        XCTAssertEqual(try ai.action(["type": "cancel", "source": "ai"]), .cancel("ai"))
        XCTAssertThrowsError(try ai.action(["type": "refresh", "source": "traffic"]))
        XCTAssertThrowsError(try ai.action(["type": "run", "program": "/bin/echo"]))
        let url = try XCTUnwrap(ai.allowedURLs?.first)
        XCTAssertEqual(try ai.action(["type": "openURL", "url": url]), .open(URL(string: url)!))
        for bad in ["file:///etc", url + "/extra", "https://example.org", "javascript:alert(1)"] {
            XCTAssertThrowsError(try ai.action(["type": "openURL", "url": bad]))
        }
    }

    func testTreeBoundsAndLocalImagePolicy() throws {
        let dir = project.appendingPathComponent("Widgets/ai")
        var validator = ViewValidator(dir)
        let button: Object = ["type": "button", "id": "b", "text": "go"]
        XCTAssertThrowsError(try validator.check(["type": "row", "children": [button, button]]))
        let cases: [Object] = [
            ["type": "iframe"], ["type": "image", "src": "../common.js"],
            ["type": "image", "src": "index.js"], ["type": "text", "text": "abc", "size": 999],
            ["type": "column", "children": Array(repeating: ["type": "spacer"], count: 641)],
            ["type": "progress", "value": 10],
            ["type": "progress", "gradient": ["#ffee00", "#ffff00"], "stops": [0.5, 0.1]],
            ["type": "button", "text": "missing ID"], ["type": "row", "padding": [-1, 2], "children": []]
        ]
        for item in cases {
            var v = ViewValidator(dir)
            XCTAssertThrowsError(try v.check(item))
        }
        var deep: Object = ["type": "spacer"]
        for _ in 1...20 { deep = ["type": "stack", "children": [deep]] }
        XCTAssertThrowsError(try validator.check(deep))
    }

    func testProjectionAndAccountIsolation() throws {
        let traffic: Object = ["ok": true, "usedGB": 0, "ts": 10, "ratio": 0, "api_key": "secret",
                               "heat": [["date": "2026-12-31", "b": 0, "cookie": "secret"]]]
        let ai: Object = ["ok": true, "account": "", "usage": ["session": ["pct": 10, "token": "secret"]]]
        let old = try UsageData.merge(["a": traffic, "b": ai, "extra": "secret"], previous: [:])
        XCTAssertFalse(String(decoding: try JSONSerialization.data(withJSONObject: old), as: UTF8.self).contains("secret"))
        let error: Object = ["ok": false, "usedGB": 0, "error": "offline", "ts": 20]
        let next = try UsageData.merge(["a": error, "b": ["ok": false, "account": ""]], previous: old)
        XCTAssertEqual((next["a"] as? Object)?["ts"] as? Int, 10)
        XCTAssertEqual((next["a"] as? Object)?["stale"] as? Bool, true)
        XCTAssertEqual((next["a"] as? Object)?["usedGB"] as? Int, 0)
        XCTAssertNil((next["b"] as? Object)?["usage"])
        let recovered = try UsageData.merge(["a": traffic], previous: next)
        XCTAssertNil((recovered["a"] as? Object)?["stale"])
        XCTAssertThrowsError(try UsageData.merge([:], previous: old))
    }

    func testSeparateJSContextAndDiagnostics() throws {
        func result(_ code: String) throws -> Object {
            try Files.decode(Worker.execute(["files": [["name": "custom.js", "code": code]],
                                             "payload": ["state": Object(), "data": Object()]]))
        }
        let value = try result("const render = () => [typeof fetch, typeof process, typeof require, typeof window]")
        XCTAssertEqual(value["tree"] as? [String], Array(repeating: "undefined", count: 4))
        XCTAssertThrowsError(try result("function render(){\n throw new Error('test')\n}")) {
            XCTAssertTrue($0.localizedDescription.contains("custom.js:2:"))
        }
        XCTAssertThrowsError(try result("function render( {")) {
            XCTAssertTrue($0.localizedDescription.contains("custom.js:"))
        }
        XCTAssertThrowsError(try result("function render(){return 'x'.repeat(2097152)}"))
    }

    func testTimeoutAndOutputLimit() throws {
        let input = try JSONSerialization.data(withJSONObject: [
            "files": [["name": "hang.js", "code": "while(true){}"]], "payload": Object()
        ])
        let start = Date()
        XCTAssertThrowsError(try ChildJob().run(program: binary, arguments: ["--js-worker"], directory: project,
                                                environment: [:], input: input, timeout: 0.5)) {
            XCTAssertTrue($0.localizedDescription.contains("超时"), $0.localizedDescription)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        XCTAssertThrowsError(try ChildJob().run(program: URL(fileURLWithPath: "/usr/bin/yes"), arguments: [],
            directory: project, environment: [:], timeout: 2, limit: 128)) {
            XCTAssertTrue($0.localizedDescription.contains("输出"))
        }
    }

    func testInheritedOutputPipeDoesNotSurviveTimeout() {
        let start = Date()
        XCTAssertThrowsError(try ChildJob().run(program: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "sleep 4 &"], directory: project, environment: [:], timeout: 0.3))
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5)
    }

    func testAddingThirdWidgetAvoidsTheFirstTwoAndTheLegacyPair() {
        let screen = CGSize(width: 1866, height: 1050)
        var occupied: [CGRect] = [294, 616].map { CGRect(x: $0, y: 30, width: 303, height: 820) }
        for _ in 1...3 {
            let origin = Placement.available(width: 303, screen: screen, occupied: occupied)
            let frame = CGRect(origin: origin, size: CGSize(width: 303, height: 810))
            XCTAssertFalse(occupied.contains(where: { $0.intersects(frame) }))
            XCTAssertTrue(CGRect(origin: .zero, size: screen).contains(frame))
            occupied.append(frame)
        }
    }

    func testLayoutsOnTwoDisplaysAndReconnection() throws {
        let screen = CGRect(x: -1920, y: 0, width: 1920, height: 1050)
        let p = Placement(["left": 40.0 as CGFloat, "top": 12.0 as CGFloat], fallback: .zero)
        XCTAssertEqual(p.frame(size: CGSize(width: 303, height: 500), visible: screen),
                       CGRect(x: -1880, y: 538, width: 303, height: 500))
        let outside = Placement([:], fallback: CGPoint(x: 2900, y: -500))
        let small = CGRect(x: 0, y: 80, width: 1024, height: 580)
        XCTAssertEqual(outside.frame(size: CGSize(width: 303, height: 1800), visible: small),
                       CGRect(x: 721, y: 80, width: 303, height: 580))
    }
}
