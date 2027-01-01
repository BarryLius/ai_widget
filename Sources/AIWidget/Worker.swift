import Foundation
import JavaScriptCore

/// One invocation per render. No native objects, file APIs, environment or network APIs are bridged.
enum Worker {
    static let outputLimit = 2 * 1024 * 1024
    static let inputLimit = 8 * 1024 * 1024

    static func main() {
        // A script can allocate a large intermediate object before returning a tiny result.
        // This watchdog lives only for the lifetime of the disposable JS process.
        let watchdog = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        watchdog.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50))
        watchdog.setEventHandler {
            var info = rusage()
            if getrusage(RUSAGE_SELF, &info) == 0, info.ru_maxrss > 256 * 1024 * 1024 {
                _exit(75)
            }
        }
        watchdog.resume()
        defer { watchdog.cancel() }
        var data: Data
        do {
            let input = FileHandle.standardInput.readDataToEndOfFile()
            guard input.count <= inputLimit else { throw WidgetError("输入超过 8 MiB") }
            data = try execute(Files.decode(input))
        } catch {
            data = (try? JSONSerialization.data(withJSONObject: ["error": String(error.localizedDescription.prefix(320))])) ?? Data()
        }
        try? FileHandle.standardOutput.write(contentsOf: data)
    }

    static func execute(_ input: Object) throws -> Data {
        guard let files = input["files"] as? [[String: String]], let payload = input["payload"] as? Object,
              let context = JSContext() else { throw WidgetError("无法初始化 JavaScriptCore") }
        var failure: WidgetError?
        var file = "index.js"
        context.exceptionHandler = { _, exception in
            guard failure == nil else { return }
            let path = exception?.forProperty("sourceURL")?.toString() ?? ""
            let line = exception?.forProperty("line")?.toInt32() ?? 0
            let column = exception?.forProperty("column")?.toInt32() ?? 0
            let name = path.hasPrefix("file:") ? URL(string: path)?.lastPathComponent ?? file : file
            failure = WidgetError("\(name):\(line):\(column) · \(exception?.toString() ?? "JS 异常")")
        }
        for script in files {
            file = script["name"] ?? "index.js"
            context.evaluateScript(script["code"] ?? "", withSourceURL: URL(fileURLWithPath: "/" + file))
            if let failure { throw failure }
        }
        // Pass a JSON string as the argument, avoiding interpolation of collector output into code.
        let json = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
        let run = context.evaluateScript("""
        (function (json) {
          const {data, state, context, event} = JSON.parse(json);
          const change = event && typeof onEvent === 'function' ? onEvent(event, state) : null;
          const next = change && change.state !== undefined ? change.state : state;
          const tree = render(data, next, context);
          return JSON.stringify({tree, state:next, action:change && change.action});
        })
        """)
        let result = run?.call(withArguments: [json])
        if let failure { throw failure }
        guard let text = result?.toString(), text.utf8.count <= outputLimit else {
            throw WidgetError("\(file) 的返回值超过 2 MiB")
        }
        return Data(text.utf8)
    }
}

/// All pipe I/O runs off the UI thread. Foundation creates a new process group on macOS.
/// Terminate the group on timeout, including grandchildren such as the Node CLI.
final class ChildJob {
    private let process = Process()
    private let lock = NSLock()
    private var reason: String?
    private var finished = false
    private var processGroup: pid_t?

    func cancel(_ message: String = "已取消") {
        lock.lock()
        defer { lock.unlock() }
        guard !finished, reason == nil else { return }
        reason = message
        if let processGroup {
            kill(-processGroup, SIGKILL)
        } else if process.isRunning {
            process.interrupt()
            kill(process.processIdentifier, SIGKILL)
        }
    }

    func run(program: URL, arguments: [String], directory: URL, environment: [String: String],
             input: Data? = nil, timeout: TimeInterval, limit: Int = Worker.inputLimit) throws -> Data {
        let output = Pipe()
        let pipe = Pipe()
        process.executableURL = program
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = environment
        process.standardInput = input == nil ? FileHandle.nullDevice : pipe
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        try lock.withLock {
            if let reason { throw WidgetError(reason) }
            try process.run()
            let pid = process.processIdentifier
            if pid > 1 && getpgid(pid) == pid { processGroup = pid }
        }
        let deadline = DispatchWorkItem { [weak self] in self?.cancel("运行超时") }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
        defer { deadline.cancel() }
        if let input {
            DispatchQueue.global().async {
                try? pipe.fileHandleForWriting.write(contentsOf: input)
                try? pipe.fileHandleForWriting.close()
            }
        }
        var bytes = Data()
        // A command can exit leaving stdout inherited by a child. Poll with a bounded
        // wait so even an orphan holding the pipe cannot keep this job alive.
        var fd = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        var buffer = [UInt8](repeating: 0, count: 65536)
        while lock.withLock({ reason == nil }) {
            let ready = Darwin.poll(&fd, 1, 250)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            if ready < 0 { cancel("无法读取子进程输出"); break }
            let length = Darwin.read(fd.fd, &buffer, buffer.count)
            if length < 0 && errno == EINTR { continue }
            if length <= 0 { break }
            if bytes.count + length > limit {
                cancel("输出超过限制")
                break
            }
            bytes.append(buffer, count: length)
        }
        process.waitUntilExit()
        try lock.withLock {
            finished = true
            if let reason { throw WidgetError(reason) }
        }
        guard process.terminationStatus == 0 else {
            throw WidgetError("子进程异常退出 (\(process.terminationStatus))")
        }
        return bytes
    }
}

struct RenderResult {
    let tree: Object
    let state: Object
    let action: Manifest.Action?

    init(script: WidgetScript, payload: Object, job: ChildJob, executable: URL) throws {
        let input = try JSONSerialization.data(withJSONObject: ["files": script.files, "payload": payload])
        guard input.count <= Worker.inputLimit else { throw WidgetError("输入超过 8 MiB") }
        let bytes = try job.run(program: executable, arguments: ["--js-worker"],
                                directory: URL(fileURLWithPath: "/"), environment: [:],
                                input: input, timeout: 2, limit: Worker.outputLimit)
        let result = try Files.decode(bytes)
        if let error = result["error"] as? String { throw WidgetError(error) }
        guard let view = result["tree"] as? Object, let next = result["state"] as? Object,
              try JSONSerialization.data(withJSONObject: next).count <= 64 * 1024
        else { throw WidgetError("render 需返回视图对象，state 需为不超过 64 KiB 的对象") }
        var validator = ViewValidator(script.directory)
        try validator.check(view)
        tree = view
        state = next
        if let request = result["action"] as? Object {
            guard payload["event"] != nil else { throw WidgetError("仅点击事件允许执行动作") }
            action = try script.manifest.action(request)
        } else {
            action = nil
        }
    }
}
