import Foundation

typealias Object = [String: Any]

struct WidgetError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

enum Files {
    static let fm = FileManager.default
    static var resources: URL {
        if let url = Bundle.main.resourceURL, fm.fileExists(atPath: url.appendingPathComponent("Widgets").path) {
            return url
        }
        return URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }
    static let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("AIWidget", isDirectory: true)

    static func create(_ dir: URL) throws {
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard try dir.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw WidgetError("不允许符号链接目录")
        }
    }

    static func local(_ name: String, in dir: URL, maxBytes: Int = 512_000) throws -> URL {
        guard name.first != ".", !name.contains("/"), !name.contains("\0"), !name.isEmpty else {
            throw WidgetError("无效的资源文件名")
        }
        let file = dir.appendingPathComponent(name)
        let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isSymbolicLink != true, info.isRegularFile == true, (info.fileSize ?? Int.max) <= maxBytes else {
            throw WidgetError("\(name) 文件类型或大小不符合要求")
        }
        return file
    }

    static func decode(_ data: Data) throws -> Object {
        guard let value = try JSONSerialization.jsonObject(with: data) as? Object else {
            throw WidgetError("需要 JSON 对象")
        }
        return value
    }

    static func read(_ file: URL) -> Object {
        (try? decode(Data(contentsOf: file))) ?? [:]
    }

    static func save(_ value: Object, at file: URL) throws {
        try create(file.deletingLastPathComponent())
        let data = try JSONSerialization.data(withJSONObject: value)
        try data.write(to: file, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

struct Source: Decodable, Equatable {
    let id: String
    let program: String?
    let arguments: [String]?
}

struct Manifest: Decodable, Equatable {
    let id, name, version, entry: String
    let apiVersion, refreshSeconds: Int
    let width, scale: CGFloat
    let sources: [Source]
    let actions: [String]
    let allowedURLs: [String]?

    var isUsage: Bool { ["traffic", "ai"].contains(id) }

    static func identifier(_ key: String) -> Bool {
        key.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z"#, options: .regularExpression) != nil
    }

    static func load(_ dir: URL) throws -> Self {
        let file = try Files.local("manifest.json", in: dir, maxBytes: 64_000)
        let m = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
        guard m.apiVersion == 1, identifier(m.id), m.id == dir.lastPathComponent,
              !m.version.isEmpty, !m.name.isEmpty, m.name.count <= 80, m.entry.hasSuffix(".js"),
              (120...1200).contains(m.width), (0.5...2).contains(m.scale),
              (30...86400).contains(m.refreshSeconds), m.sources.count <= 8,
              Set(m.actions).isSubset(of: ["refresh", "cancel", "openURL"]),
              Set(m.sources.map(\.id)).count == m.sources.count else {
            throw WidgetError("manifest.json 的 ID、版本、尺寸、刷新间隔或动作无效")
        }
        for source in m.sources {
            guard identifier(source.id) else { throw WidgetError("数据源 ID 无效") }
            if let program = source.program {
                guard !m.isUsage, program.hasPrefix("/"), program.utf8.count <= 1024,
                      (source.arguments ?? []).reduce(0, { $0 + $1.utf8.count + 4 }) <= 4096, !program.contains("\0"),
                      !(source.arguments ?? []).contains(where: { $0.contains("\0") }) else {
                    throw WidgetError("采集程序需要绝对路径，内置组件禁止覆盖采集程序")
                }
            } else if !m.isUsage || m.id != source.id || source.arguments != nil {
                throw WidgetError("未声明采集程序")
            }
        }
        if m.isUsage && m.sources.isEmpty { throw WidgetError("缺少内置数据源") }
        for address in m.allowedURLs ?? [] {
            guard let url = URL(string: address), url.scheme == "https", url.host != nil,
                  url.user == nil, url.password == nil else { throw WidgetError("仅允许 HTTPS 链接") }
        }
        return m
    }

    enum Action: Equatable {
        case refresh(String), cancel(String), open(URL)
    }
    func action(_ value: Object) throws -> Action {
        if let type = value["type"] as? String, actions.contains(type) {
            if type == "openURL", let raw = value["url"] as? String,
               allowedURLs?.contains(raw) == true, let url = URL(string: raw) {
                return .open(url)
            }
            if let id = value["source"] as? String, sources.contains(where: { $0.id == id }) {
                if type == "cancel" { return .cancel(id) }
                if type == "refresh" { return .refresh(id) }
            }
        }
        throw WidgetError("脚本请求了未授权的动作、链接或数据源")
    }
}

struct WidgetScript {
    let directory: URL
    let manifest: Manifest
    let files: [[String: String]]

    init(directory: URL) throws {
        self.directory = directory
        let m = try Manifest.load(directory)
        manifest = m
        func script(_ dir: URL, _ name: String) throws -> [String: String] {
            ["name": name, "code": try String(contentsOf: Files.local(name, in: dir), encoding: .utf8)]
        }
        var scripts = [[String: String]]()
        if m.isUsage {
            scripts.append(try script(directory.deletingLastPathComponent(), "common.js"))
        }
        scripts.append(try script(directory, m.entry))
        files = scripts
    }
}

extension Dictionary where Key == String, Value == Any {
    // JavaScript String.length and attributed-string ranges both count UTF-16 units.
    func emphasisRange(in text: String) -> NSRange? {
        let string = text as NSString
        guard let start = self["start"] as? Int, (0..<string.length).contains(start),
              string.rangeOfComposedCharacterSequence(at: start).location == start else { return nil }
        return NSRange(location: start, length: string.length - start)
    }
}

struct ViewValidator {
    private var ids = Set<String>()
    private var count = 0
    private var points = 0
    private let directory: URL

    init(_ directory: URL) { self.directory = directory }

    mutating func check(_ node: Object, depth: Int = 0) throws {
        count += 1
        let containers = ["row", "column", "stack", "scroll"]
        let charts = ["barChart", "heatmap"]
        guard depth <= 18, count <= 640, let type = node["type"] as? String,
              (containers + charts + ["spacer", "image", "text", "button", "progress", "shape"]).contains(type)
        else { throw WidgetError("无效的控件类型，或视图过大、嵌套过深") }
        if let id = node["id"] as? String {
            guard !id.isEmpty, id.utf8.count <= 128, ids.insert(id).inserted else {
                throw WidgetError("控件 ID 为空或重复 · \(id.prefix(80))")
            }
        } else if type == "button" || charts.contains(type) {
            throw WidgetError("\(type) 缺少 ID")
        }
        for key in ["width", "height", "size", "tracking", "radius", "frameWidth", "gap", "flex", "pace", "value"] {
            if let raw = node[key] {
                let minValue = key == "tracking" ? -8.0 : 0
                let maxValue = ["value", "pace"].contains(key) ? 1 : key == "size" ? 160.0 : 4096
                guard let n = raw as? NSNumber, (minValue...maxValue).contains(n.doubleValue)
                else { throw WidgetError("\(type).\(key) 超出范围") }
            }
        }
        if let raw = node["alignSelf"], !["start", "center", "end"].contains(raw as? String ?? "") {
            throw WidgetError("alignSelf 无效")
        }
        let emphasis = node["emphasis"] as? Object
        for raw in [node["weight"], node["detailWeight"], emphasis?["weight"]].compactMap({ $0 }) {
            guard let value = raw as? Int, (100...900).contains(value) else {
                throw WidgetError("字重超出范围")
            }
        }
        if let raw = node["heatPaddingTop"] {
            guard let padding = raw as? NSNumber, (2...128).contains(padding.doubleValue) else {
                throw WidgetError("热力图上边距超出范围")
            }
        }
        if let raw = node["padding"] {
            let values = raw as? [NSNumber] ?? (raw as? NSNumber).map { [$0, $0] } ?? []
            guard values.count == 2, values.allSatisfy({ (0...512).contains($0.doubleValue) })
            else { throw WidgetError("padding 无效") }
        }
        if let gradient = node["gradient"] as? [String] {
            guard (2...16).contains(gradient.count) else { throw WidgetError("渐变色数量无效") }
            if let stops = node["stops"] as? [Double] {
                guard stops.count == gradient.count, stops == stops.sorted(),
                      stops.allSatisfy({ (0...1).contains($0) }) else { throw WidgetError("渐变色标无效") }
            }
        }
        if type == "image" {
            let src = node["src"] as? String ?? ""
            let file = try Files.local(src, in: directory, maxBytes: 4_194_304)
            guard ["png", "jpg", "jpeg", "svg"].contains(file.pathExtension.lowercased()) else {
                throw WidgetError("图片格式不支持")
            }
        }
        if ["text", "button"].contains(type) {
            guard let text = node["text"] as? String, text.utf8.count <= 4096 else {
                throw WidgetError("文字缺失或过长")
            }
            if let raw = node["emphasis"] {
                guard let emphasis = raw as? Object, emphasis.emphasisRange(in: text) != nil else {
                    throw WidgetError("emphasis.start 必须落在文字的字符起点")
                }
            }
        }
        if charts.contains(type) {
            guard let days = node["points"] as? [Object], days.count <= 732,
                  days.allSatisfy({ ($0["date"] as? String)?.utf8.count == 10 &&
                      ($0["value"] as? NSNumber)?.doubleValue.isFinite == true &&
                      ($0["lines"] as? [Object] ?? []).count <= 128 }) else {
                throw WidgetError("图表数据无效或超出限制")
            }
            points += days.count
            guard points <= 4096 else { throw WidgetError("图表数据过多") }
        }
        if containers.contains(type) {
            guard let children = node["children"] as? [Object] else { throw WidgetError("缺少 children") }
            for child in children { try check(child, depth: depth + 1) }
        } else if node["children"] != nil { throw WidgetError("此控件不允许子视图") }
    }
}
