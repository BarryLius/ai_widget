import AppKit

umask(0o077)
signal(SIGPIPE, SIG_IGN)
if CommandLine.arguments.contains("--js-worker") {
    Worker.main()
} else {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
