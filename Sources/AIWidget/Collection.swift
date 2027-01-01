import AppKit

/// Project only display fields into JS. Never pass a command, credential, or raw account file.
enum UsageData {
    private static let fields: Set<String> = [
        "label", "ok", "plan", "account", "accountUrl", "unit", "ratio", "resetISO", "error",
        "costEstimated", "costNote", "source", "quotaWarning", "ts", "usedGB", "totalGB", "remainGB",
        "cycleStartISO", "lastSuccessTs", "sub"
    ]

    private static func scalar(_ value: Any) -> Bool {
        value is String || value is NSNumber || value is NSNull
    }

    private static func project(_ object: Object) -> Object {
        var result = object.filter { fields.contains($0.key) && ($0.value is String || $0.value is NSNumber) }
        if let usage = object["usage"] as? Object {
            var windows = usage.filter { scalar($0.value) && ["cached", "source", "updatedAt"].contains($0.key) }
            func quota(_ value: Object) -> Object {
                value.filter { scalar($0.value) && ["pct", "name", "resetISO", "windowHours"].contains($0.key) }
            }
            for kind in ["session", "week", "opus"] {
                if let value = usage[kind] as? Object { windows[kind] = quota(value) }
            }
            if let scoped = usage["scoped"] as? [Object] { windows["scoped"] = scoped.map(quota) }
            result["usage"] = windows
        }
        if let stats = object["stats"] as? Object {
            var limits: Object = [:]
            for key in ["today", "week"] {
                limits[key] = (stats[key] as? Object)?.filter { scalar($0.value) && ["limit_cost", "limit_tokens"].contains($0.key) }
            }
            result["stats"] = limits
        }
        for key in ["series", "heat", "recent"] {
            if let days = object[key] as? [Object] {
                result[key] = days.map { day -> Object in
                    var entry = day.filter { scalar($0.value) && ["date", "b", "cost", "tokens"].contains($0.key) }
                    if let models = day["models"] as? [Object] {
                        entry["models"] = models.map { $0.filter { scalar($0.value) && ["name", "cost", "tokens"].contains($0.key) } }
                    }
                    return entry
                }
            }
        }
        return result
    }

    static func merge(_ fresh: Object, previous: Object) throws -> Object {
        var result = fresh.filter { scalar($0.value) && ["ts", "date", "asOf"].contains($0.key) }
        var count = 0
        for (key, value) in fresh {
            guard let card = value as? Object, let ok = card["ok"] as? Bool else { continue }
            count += 1
            var next = project(card)
            // Only traffic may reuse a complete card. Account-bound quota fallback
            // belongs in the collector, which can verify an account fingerprint.
            if !ok, card["usedGB"] != nil, var old = previous[key] as? Object, old["ok"] as? Bool == true {
                old["stale"] = true
                old["staleError"] = card["error"] as? String ?? "刷新失败"
                next = old
            }
            result[key] = next
        }
        guard count > 0 else { throw WidgetError("未取得有效读数") }
        return result
    }

    static func stale(_ previous: Object, error: String) -> Object {
        previous.mapValues { value -> Any in
            guard var card = value as? Object, card["ok"] as? Bool == true else { return value }
            card["stale"] = true
            card["staleError"] = error
            return card
        }
    }
}

struct Collector {
    let program: URL
    let arguments: [String]
    let directory: URL
    let timeout: TimeInterval
    let builtin: Bool

    init(_ source: Source, widget: URL, home: URL) throws {
        if let path = source.program {
            program = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            arguments = source.arguments ?? []
            directory = widget
            timeout = 90
            builtin = false
        } else {
            let python = ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"]
                .first(where: Files.fm.isExecutableFile(atPath:))
            guard let python else { throw WidgetError("未找到 Python 3") }
            program = URL(fileURLWithPath: python)
            arguments = ["-B", Files.resources.appendingPathComponent("Collectors/\(source.id)/fetch-usage.py").path]
            directory = home.appendingPathComponent("Data/\(source.id)")
            try Files.create(directory)
            timeout = source.id == "ai" ? 270 : 90
            builtin = true
        }
    }

    func prompt(widgetName: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "允许“\(widgetName)”运行本地采集程序？"
        let args = (try? JSONEncoder().encode(arguments)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        alert.informativeText = """
        程序　\(program.path)
        参数　\(args)
        目录　\(directory.path)

        命令将以你的身份运行，可读写文件并联网。请仅允许信任的程序。本次授权在组件重新载入或应用退出时失效。
        """
        alert.alertStyle = .warning
        alert.addButton(withTitle: "不允许")
        alert.addButton(withTitle: "允许运行")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertSecondButtonReturn
    }

    func collect(job: ChildJob, previous: Object) throws -> Object {
        var env = ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
                   "LANG": "en_US.UTF-8", "HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory()]
        if builtin {
            env["AIWIDGET_DATA_DIR"] = directory.path
            if let codex = ProcessInfo.processInfo.environment["CODEX_HOME"] { env["CODEX_HOME"] = codex }
        }
        let bytes = try job.run(program: program, arguments: arguments, directory: directory,
                                environment: env, timeout: timeout)
        let output = try Files.decode(bytes)
        if let fatal = output["fatal"] as? String { throw WidgetError(String(fatal.prefix(160))) }
        return builtin ? try UsageData.merge(output, previous: previous) : output
    }
}
