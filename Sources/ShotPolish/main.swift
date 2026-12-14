import AppKit

MainActor.assumeIsolated {
    if CommandLine.arguments.contains("--selftest") { SelfTest.run() }
    let app = NSApplication.shared
    let delegate = AppDelegate()   // NSApplication.delegate is weak – kept alive while run() blocks
    app.delegate = delegate
    app.setActivationPolicy(.accessory) // menu bar only, no Dock icon
    app.run()
}
