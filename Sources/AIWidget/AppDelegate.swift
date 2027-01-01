import AppKit

/// Monitor both file writes and editor saves that replace a file via rename.
final class ScriptWatcher {
    private var watches: [DispatchSourceFileSystemObject] = []
    private var pending: DispatchWorkItem?

    func watch(_ urls: [URL], changed: @escaping () -> Void) {
        watches.forEach { $0.cancel() }
        watches.removeAll()
        for url in urls {
            let fd = open(url.path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd, eventMask: [.write, .rename, .delete, .revoke], queue: .main)
            source.setCancelHandler { close(fd) }
            source.setEventHandler { [weak self] in
                self?.pending?.cancel()
                let item = DispatchWorkItem(block: changed)
                self?.pending = item
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: item)
            }
            watches.append(source)
            source.resume()
        }
    }

    deinit { watches.forEach { $0.cancel() } }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let menu = NSMenu()
    private var item: NSStatusItem!
    private var sessions: [String: WidgetSession] = [:]
    private var failures: [String: String] = [:]
    private let watcher = ScriptWatcher()
    private var timer: Timer?
    private var appearance: NSKeyValueObservation?
    private var legacy: Object = [:]
    private var preferences: Object = [:]
    private let sample = CommandLine.arguments.contains("--sample")
    private var home: URL { sample ? Files.support.appendingPathComponent("Preview") : Files.support }
    private var widgets: URL { home.appendingPathComponent("Widgets") }
    private var prefsFile: URL { home.appendingPathComponent("preferences.json") }
    private var lockFD: Int32 = -1
    private var overlay = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            try Files.create(home)
            lockFD = open(home.appendingPathComponent("instance.lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
                NSApp.terminate(nil)
                return
            }
            try Files.create(widgets)
            let packaged = Files.resources.appendingPathComponent("Widgets")
            for name in ["common.js", "ai", "traffic"] {
                let dest = widgets.appendingPathComponent(name)
                if !Files.fm.fileExists(atPath: dest.path) {
                    try Files.fm.copyItem(at: packaged.appendingPathComponent(name), to: dest)
                }
            }
        } catch {
            NSAlert(error: error).runModal()
            NSApp.terminate(nil)
            return
        }
        preferences = Files.read(prefsFile)
        legacy = Files.read(Files.support.appendingPathComponent("LegacyLayout.json"))
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "rectangle.3.group", accessibilityDescription: "AIWidget")
        item.button?.toolTip = sample ? "AIWidget · 示例数据" : "AIWidget"
        menu.delegate = self
        item.menu = menu
        reload()
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in self?.tick() }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        appearance = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.sessions.values.forEach { $0.render() } }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(reposition),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(wake), name: NSWorkspace.didWakeNotification, object: nil)
        center.addObserver(self, selector: #selector(reposition),
                           name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
    }

    private func tick() { sessions.values.forEach { $0.tick() } }
    @objc private func wake() { reposition(); tick() }
    @objc private func reposition() { sessions.values.filter { !$0.hidden }.forEach { $0.panel.fit() } }

    @objc private func reload() {
        failures.removeAll()
        let urls = (try? Files.fm.contentsOfDirectory(at: widgets,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])) ?? []
        let directories = urls.filter {
            let info = try? $0.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return info?.isDirectory == true && info?.isSymbolicLink != true
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        var watched = [widgets, widgets.appendingPathComponent("common.js")]
        let names = directories.map(\.lastPathComponent)
        for id in Array(sessions.keys) where !names.contains(id) { sessions.removeValue(forKey: id)?.close() }
        let legacyActive = !NSRunningApplication.runningApplications(withBundleIdentifier: "tracesOf.Uebersicht").isEmpty
        for dir in directories {
            let id = dir.lastPathComponent
            watched.append(dir)
            let files = (try? Files.fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            watched += files.filter { ["js", "json", "png", "svg", "jpg", "jpeg"].contains($0.pathExtension) }.prefix(64)
            do {
                let script = try WidgetScript(directory: dir)
                if let current = sessions[id] {
                    current.reload(script)
                } else {
                    var layout = legacy[id] as? Object ?? [:]
                    // Trial copies should remain visible alongside the legacy widgets.
                    if legacyActive {
                        layout["left"] = nil
                        layout["top"] = nil
                    }
                    let origin = freePosition(script.manifest, avoidLegacy: legacyActive)
                    let session = WidgetSession(script, home: home, sample: sample,
                        fallback: origin, legacy: layout)
                    sessions[id] = session
                    session.panel.ignoresMouseEvents = preferences["passthrough"] as? Bool == true
                    session.hidden = preferences["hidden." + id] as? Bool == true
                }
            } catch {
                let msg = "\(id)/manifest.json · \(error.localizedDescription)"
                failures[id] = msg
                sessions[id]?.invalidScript(msg)
            }
        }
        watcher.watch(watched) { [weak self] in self?.reload() }
    }

    private func freePosition(_ m: Manifest, avoidLegacy: Bool) -> CGPoint {
        guard let screen = NSScreen.screens.first else { return CGPoint(x: 24, y: 30) }
        let size = screen.visibleFrame.size
        var occupied: [CGRect] = []
        if avoidLegacy {
            for case let info as Object in legacy.values where info["left"] != nil {
                let p = Placement(info, fallback: .zero)
                occupied.append(CGRect(x: p.left, y: p.top, width: 303, height: size.height))
            }
        }
        for session in sessions.values where !session.hidden {
            let p = session.panel.placement
            if let display = p.display, display != screen.displayKey { continue }
            let manifest = session.script.manifest
            let height = session.panel.isVisible ? session.panel.frame.height : size.height
            occupied.append(CGRect(x: p.left, y: p.top, width: ceil(manifest.width * manifest.scale), height: height))
        }
        return Placement.available(width: ceil(m.width * m.scale), screen: size, occupied: occupied)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        @discardableResult
        func add(_ title: String, _ selector: Selector? = nil, id: String? = nil, checked: Bool = false) -> NSMenuItem {
            let entry = menu.addItem(withTitle: title, action: selector, keyEquivalent: "")
            entry.target = self
            entry.representedObject = id
            entry.state = checked ? .on : .off
            return entry
        }
        add(sample ? "AIWidget · 示例模式" : "AIWidget · 桌面组件")
        for id in sessions.keys.sorted() {
            guard let session = sessions[id] else { continue }
            menu.addItem(.separator())
            add(session.name, #selector(toggle(_:)), id: id, checked: !session.hidden)
            if session.busy {
                add("取消采集", #selector(cancel(_:)), id: id)
            } else if !session.hidden && !session.script.manifest.sources.isEmpty {
                add("立即刷新", #selector(refresh(_:)), id: id)
            }
            if let issue = session.issue { add(String(issue.prefix(52))).toolTip = issue }
        }
        for (id, failure) in failures where sessions[id] == nil {
            add(String(failure.prefix(52))).toolTip = failure
        }
        menu.addItem(.separator())
        add("点击穿透", #selector(passthrough), checked: preferences["passthrough"] as? Bool == true)
        add("临时置顶", #selector(front), checked: overlay)
        add("移到当前屏幕", #selector(moveHere))
        if !legacy.isEmpty { add("恢复旧版布局", #selector(restore)) }
        menu.addItem(.separator())
        add("打开组件目录…", #selector(openFolder))
        if sessions["focus"] == nil { add("添加示例组件", #selector(example)) }
        add("重新载入脚本", #selector(reload)).keyEquivalent = "r"
        menu.addItem(.separator())
        add("退出 AIWidget", #selector(quit)).keyEquivalent = "q"
    }

    @objc private func toggle(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String, let session = sessions[id] else { return }
        session.hidden.toggle()
        preferences["hidden." + id] = session.hidden
        storePreferences()
    }
    private func storePreferences() {
        do { try Files.save(preferences, at: prefsFile) } catch { NSAlert(error: error).runModal() }
    }
    @objc private func refresh(_ item: NSMenuItem) {
        if let id = item.representedObject as? String { sessions[id]?.refresh(manual: true) }
    }
    @objc private func cancel(_ item: NSMenuItem) {
        if let id = item.representedObject as? String { sessions[id]?.cancel() }
    }
    @objc private func passthrough() {
        let enabled = preferences["passthrough"] as? Bool != true
        preferences["passthrough"] = enabled
        sessions.values.forEach { $0.panel.ignoresMouseEvents = enabled }
        storePreferences()
    }
    @objc private func front() {
        overlay.toggle()
        for session in sessions.values {
            session.panel.level = overlay ? .floating : NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        }
    }
    @objc private func moveHere() {
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        var x: CGFloat = 24
        for s in sessions.values.sorted(by: { $0.name < $1.name }) where !s.hidden {
            s.panel.placement = Placement([:], fallback: CGPoint(x: x, y: 24))
            s.panel.placement.display = screen?.displayKey
            s.panel.fit()
            s.save()
            x += s.panel.frame.width + 20
        }
    }
    @objc private func restore() {
        legacy = Files.read(Files.support.appendingPathComponent("LegacyLayout.json"))
        for (id, session) in sessions {
            if let layout = legacy[id] as? Object { session.restore(layout) }
        }
    }
    @objc private func example() {
        do {
            try Files.fm.copyItem(at: Files.resources.appendingPathComponent("Examples/focus"),
                                  to: widgets.appendingPathComponent("focus"))
            reload()
        } catch { NSAlert(error: error).runModal() }
    }
    @objc private func openFolder() { NSWorkspace.shared.open(widgets) }
    @objc private func quit() { NSApp.terminate(nil) }
    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        sessions.values.forEach { $0.close() }
        if lockFD >= 0 { close(lockFD) }
    }
}
