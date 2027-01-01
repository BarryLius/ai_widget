import AppKit

/// The main thread owns all session state. Jobs return immutable results to that thread.
/// One render at a time preserves click ordering. Timer/appearance invalidations coalesce.
final class WidgetSession {
    private(set) var script: WidgetScript
    let panel: DesktopPanel
    let home: URL
    let instanceID: String
    let sample: Bool
    var executableURL = Bundle.main.executableURL
    var requestPermission: (Collector, String) -> Bool = { $0.prompt(widgetName: $1) }
    private var stateFile: URL { home.appendingPathComponent("State/\(script.manifest.id)/\(instanceID).json") }
    private var snapshotFile: URL { home.appendingPathComponent("Data/\(script.manifest.id)/last-display.json") }
    private(set) var state: Object = [:]
    private(set) var outputs: [String: Object] = [:]
    private(set) var errors: [String: String] = [:]
    private var permissions: [String: Bool] = [:]
    private var collectors: [String: ChildJob] = [:]
    private var renderJob: ChildJob?
    private var invalidated = false
    private var clicks: [String] = []
    private var activeClick: String?
    private var saving: DispatchWorkItem?
    private var nextRefresh: [String: Date] = [:]
    private var stopped = false
    private var scriptError: String?
    private var loadError: String?
    private(set) var lastTree: Object?
    var name: String { script.manifest.name }
    var busy: Bool { !collectors.isEmpty }
    var issue: String? { loadError ?? scriptError ?? errors.values.first }
    var darkOverride: Bool?
    var hidden = false {
        didSet {
            if hidden {
                discardRender()
                cancel()
                panel.finishTransition()
                panel.orderOut(nil)
            } else {
                nextRefresh.removeAll()
                tick()
            }
        }
    }

    init(_ script: WidgetScript, home: URL, instance: String = "main", sample: Bool = false,
         fallback: CGPoint, legacy: Object = [:]) {
        self.home = home
        self.script = script
        self.instanceID = instance
        self.sample = sample
        let id = script.manifest.id
        let saved = Files.read(home.appendingPathComponent("State/\(id)/\(instance).json"))
        let layout = saved.isEmpty ? legacy : saved
        state = layout["state"] as? Object ?? [:]
        panel = DesktopPanel(Placement(layout, fallback: fallback))
        panel.title = script.manifest.name
        panel.onMove = { [weak self] in self?.scheduleSave() }
        panel.canvas.onEvent = { [weak self] in self?.click($0) }
        if !sample && id == "traffic" { outputs[id] = Files.read(snapshotFile) }
    }

    func save() {
        saving?.cancel()
        let p = panel.placement
        var layout: Object = ["left": p.left, "top": p.top, "state": state]
        layout["display"] = p.display
        do { try Files.save(layout, at: stateFile) }
        catch { panel.report("保存状态失败 · " + error.localizedDescription) }
    }

    private func scheduleSave() {
        saving?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.save() }
        saving = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: item)
    }

    private func discardRender() {
        renderJob?.cancel()
        renderJob = nil
        clicks.removeAll()
        activeClick = nil
    }

    func reload(_ next: WidgetScript) {
        guard next.manifest.id == script.manifest.id else { return }
        loadError = nil
        let changed = script.manifest.sources != next.manifest.sources
        if changed || script.manifest.refreshSeconds != next.manifest.refreshSeconds {
            nextRefresh.removeAll()
        }
        discardRender()
        permissions.removeAll()
        if changed {
            for job in collectors.values { job.cancel() }
            collectors.removeAll()
            outputs.removeAll()
            errors.removeAll()
        }
        script = next
        panel.title = name
        if changed { refresh() } else { render() }
    }

    func invalidScript(_ message: String) {
        loadError = message
        discardRender()
        permissions.removeAll()
        for job in collectors.values { job.cancel() }
        collectors.removeAll()
        if !hidden { panel.report(message) }
    }

    func tick(now: Date = Date()) {
        guard !stopped, !hidden, loadError == nil else { return }
        let due = script.manifest.sources.filter { (nextRefresh[$0.id] ?? .distantPast) <= now }
        if due.isEmpty { render() } else { collect(due, manual: false, now: now) }
    }

    func refresh(sourceID: String? = nil, manual: Bool = false) {
        let sources = script.manifest.sources.filter { sourceID == nil || $0.id == sourceID }
        collect(sources, manual: manual, now: Date())
    }

    private func collect(_ sources: [Source], manual: Bool, now: Date) {
        guard !stopped, !hidden, loadError == nil else { return }
        for source in sources {
            let id = source.id
            guard collectors[id] == nil else { continue }
            nextRefresh[id] = now.addingTimeInterval(TimeInterval(script.manifest.refreshSeconds))
            do {
                if sample {
                    let file = try Files.local("sample.json", in: script.directory, maxBytes: Worker.inputLimit)
                    outputs[id] = try Files.decode(Data(contentsOf: file))
                    errors[id] = nil
                    continue
                }
                let command = try Collector(source, widget: script.directory, home: home)
                if !command.builtin {
                    if permissions[id] == nil || (manual && permissions[id] == false) {
                        permissions[id] = false
                        let granted = requestPermission(command, name)
                        // A modal sheet runs a nested event loop. Recheck the manifest and
                        // visibility before starting the program the user just reviewed.
                        guard !stopped, !hidden, loadError == nil, permissions[id] != nil,
                              script.manifest.sources.contains(source) else { return }
                        permissions[id] = granted
                    }
                    guard permissions[id] == true else { throw WidgetError("未授权采集命令") }
                }
                let job = ChildJob()
                collectors[id] = job
                errors[id] = nil
                let previous = outputs[id] ?? [:]
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    let result = Result { try command.collect(job: job, previous: previous) }
                    DispatchQueue.main.async {
                        self?.finish(id: id, job: job, result: result)
                    }
                }
            } catch { errors[id] = error.localizedDescription }
        }
        render()
    }

    private func finish(id: String, job: ChildJob, result: Result<Object, Error>) {
        guard !stopped, collectors[id] === job else { return }
        collectors[id] = nil
        do {
            let value = try result.get()
            outputs[id] = value
            if script.manifest.id == "traffic" {
                try Files.save(value, at: snapshotFile)
            }
        } catch {
            let message = error.localizedDescription
            errors[id] = message
            if script.manifest.isUsage {
                outputs[id] = UsageData.stale(outputs[id] ?? [:], error: message)
            }
        }
        render()
    }

    func cancel(_ id: String? = nil) {
        for (key, job) in collectors where id == nil || key == id {
            collectors[key] = nil
            job.cancel()
            errors[key] = "已取消"
        }
        render()
    }

    func click(_ id: String) {
        guard !hidden, !stopped, clicks.count < 16 else { return }
        if id == "refresh" && (busy || activeClick == id || clicks.contains(id)) { return }
        clicks.append(id)
        render()
    }

    func render() {
        guard !stopped, !hidden, loadError == nil else { return }
        guard renderJob == nil else { invalidated = true; return }
        invalidated = false
        let dark = darkOverride ?? (NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
        let current = script
        let sources = current.manifest.sources
        let context: Object = ["theme": dark ? "dark" : "light", "width": current.manifest.width,
                               "loading": busy, "error": errors.values.first ?? "", "sample": sample,
                               "now": Date().timeIntervalSince1970 * 1000]
        let data: Object = sources.count == 1 ? (outputs[sources[0].id] ?? [:]) : outputs
        var payload: Object = ["context": context, "data": data, "state": state]
        let hasClick = !clicks.isEmpty
        activeClick = hasClick ? clicks.removeFirst() : nil
        if let activeClick { payload["event"] = ["type": "click", "id": activeClick] }
        guard let executable = executableURL else { return }
        let job = ChildJob()
        renderJob = job
        let input = payload
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try RenderResult(script: current, payload: input, job: job, executable: executable) }
            DispatchQueue.main.async {
                guard let self, !self.stopped, self.renderJob === job else { return }
                self.renderJob = nil
                let clickedID = self.activeClick
                self.activeClick = nil
                do {
                    let view = try result.get()
                    self.scriptError = nil
                    self.state = view.state
                    if hasClick { self.save() }
                    if !self.hidden && self.loadError == nil {
                        self.lastTree = view.tree
                        self.panel.present(view.tree, script: current, dark: dark,
                                           interactive: hasClick, clickedID: clickedID)
                    }
                    if let action = view.action { self.act(action) }
                } catch {
                    let detail = error.localizedDescription
                    let message = detail.contains(".js:") ? detail : "\(current.manifest.entry) · \(detail)"
                    self.scriptError = message
                    if !self.hidden { self.panel.report(message) }
                }
                if self.renderJob == nil && (self.invalidated || !self.clicks.isEmpty) { self.render() }
            }
        }
    }

    private func act(_ action: Manifest.Action) {
        guard !hidden, !stopped else { return }
        switch action {
        case .refresh(let id): refresh(sourceID: id, manual: true)
        case .cancel(let id): cancel(id)
        case .open(let url): NSWorkspace.shared.open(url)
        }
    }

    func restore(_ layout: Object) {
        panel.placement = Placement(layout, fallback: .zero)
        state = layout["state"] as? Object ?? [:]
        save()
        reload(script)
    }

    func close() {
        stopped = true
        save()
        renderJob?.cancel()
        for job in collectors.values { job.cancel() }
        panel.finishTransition()
        panel.close()
    }
}
