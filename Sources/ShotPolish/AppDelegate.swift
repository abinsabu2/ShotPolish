import AppKit
import Carbon.HIToolbox
import ImageIO
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var hotKeys: [GlobalHotKey] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "ShotPolish")
        let menu = NSMenu()
        menu.delegate = self   // rebuilt on open: checkmarks + history stay current
        statusItem.menu = menu
        NSApp.mainMenu = Self.editMenu()

        // ⌃⌥ combos: ⌘⇧3/4/5 belong to macOS, ⌃⌥V to HaloNotch.
        let actions: [(Int, () -> Void)] = [(kVK_ANSI_S, captureArea), (kVK_ANSI_F, captureScreen),
                                            (kVK_ANSI_T, captureText), (kVK_ANSI_Q, quickSave)]
        hotKeys = actions.map { key, action in GlobalHotKey(keyCode: UInt32(key)) { MainActor.assumeIsolated { action() } } }

        // `open ShotPolish.app --args <image>` opens an image directly.
        if let path = CommandLine.arguments.dropFirst().first(where: { !$0.hasPrefix("-") }), let image = Self.load(URL(fileURLWithPath: path)) {
            EditorWindow.show(image)
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        item(menu, "Capture Area or Window", #selector(captureArea), key: "s")
        item(menu, "Capture Full Screen", #selector(captureScreen), key: "f")
        item(menu, "Capture Text (OCR)", #selector(captureText), key: "t")
        item(menu, "Quick Save Area", #selector(quickSave), key: "q")
        item(menu, "Record Screen…", #selector(recordScreen))
        menu.addItem(.separator())

        let delay = submenu(menu, "Delay")
        for seconds in [0, 3, 5, 10, 30] {
            item(delay, seconds == 0 ? "None" : "\(seconds) seconds", #selector(setDelay(_:)), tag: seconds).state = Prefs.delay == seconds ? .on : .off
        }
        let format = submenu(menu, "Save Format")
        for (i, f) in ExportFormat.allCases.enumerated() {
            item(format, f.rawValue, #selector(setFormat(_:)), tag: i).state = Prefs.format == f ? .on : .off
        }
        let folder = submenu(menu, "Save Folder: \(FileManager.default.displayName(atPath: Prefs.saveFolder.path))")
        item(folder, "Choose Folder…", #selector(chooseSaveFolder))
        item(folder, "Show in Finder", #selector(showSaveFolder))
        let history = submenu(menu, "History")
        let recent = History.recent(10)
        let title = DateFormatter()
        title.dateStyle = .short
        title.timeStyle = .medium
        title.doesRelativeDateFormatting = true
        for url in recent {
            let date = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
            let entry = item(history, title.string(from: date), #selector(openHistory(_:)))
            entry.representedObject = url
            entry.image = Self.thumbnail(url)
        }
        if recent.isEmpty { history.addItem(withTitle: "No captures yet", action: nil, keyEquivalent: "") }
        history.addItem(.separator())
        item(history, "Show in Finder", #selector(showHistoryFolder))

        let texts = submenu(menu, "Copied Text")
        for text in TextHistory.recent {
            let line = text.split(separator: "\n").first.map(String.init) ?? text
            let entry = item(texts, line.count > 48 ? String(line.prefix(47)) + "…" : line, #selector(copySavedText(_:)))
            entry.representedObject = text
            entry.toolTip = text
        }
        if texts.items.isEmpty {
            texts.addItem(withTitle: "Capture Text (⌃⌥T) to fill this", action: nil, keyEquivalent: "")
        } else {
            texts.addItem(.separator())
            item(texts, "Clear", #selector(clearSavedText))
        }

        item(menu, "Open Image…", #selector(openImage))
        item(menu, "Open at Login", #selector(toggleOpenAtLogin)).state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit ShotPolish", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    // MARK: Capture

    @objc func captureArea() { capture(.edit) }   // overlay: drag an area or click a window
    @objc func captureScreen() { capture(.edit, screencapture: Self.screenUnderMouse()) }
    @objc func captureText() { capture(.text) }
    @objc func quickSave() { capture(.quickSave) }

    /// macOS' own recording toolbar (area or screen, microphone, clicks); trim the result in QuickTime Player.
    @objc func recordScreen() {
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/System/Applications/Utilities/Screenshot.app"),
                                           configuration: NSWorkspace.OpenConfiguration())
    }

    /// Without `screencapture` args the selection overlay opens.
    private func capture(_ mode: CaptureMode, screencapture args: [String]? = nil) {
        guard OverlayController.current == nil else { return }
        guard CGPreflightScreenCaptureAccess() else {
            if !CGRequestScreenCaptureAccess() {
                alert("ShotPolish needs Screen Recording permission",
                      info: "Turn on ShotPolish in System Settings › Privacy & Security › Screen & System Audio Recording, then reopen ShotPolish.")
            }
            return
        }
        let delay = Prefs.delay
        if delay > 0 { Toast.show(text: "Capturing in \(delay) s…", seconds: Double(delay) - 0.4) }
        Task { @MainActor [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            if let args { self?.runScreencapture(args, mode) } else { await self?.openOverlay(mode) }
        }
    }

    private func openOverlay(_ mode: CaptureMode) async {
        let windows = Geometry.windows(primaryHeight: NSScreen.screens.first?.frame.height ?? 0)
        do {
            let screens = try await ScreenGrabber.freeze()
            guard OverlayController.current == nil else { return }
            OverlayController.open(screens: screens, windowList: windows, mode: mode) { [weak self] image, mode in
                self?.deliver(image, mode)
            }
        } catch {
            runScreencapture(["-i", "-o"], mode)   // ScreenCaptureKit failed: macOS' own selection (-o: no window shadow)
        }
    }

    /// Overlay result → the same path as a `screencapture` file.
    private func deliver(_ image: CGImage, _ mode: CaptureMode) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ShotPolish-\(UUID().uuidString).png")
        guard let data = Exporter.data(image, format: .png, quality: 1), (try? data.write(to: url)) != nil else { return }
        captured(url, mode)
    }

    private func runScreencapture(_ args: [String], _ mode: CaptureMode) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ShotPolish-\(UUID().uuidString).png")
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        task.arguments = args + ["-x", url.path]   // -x: no sound
        task.terminationHandler = { [weak self] _ in
            Task { @MainActor in self?.captured(url, mode) }
        }
        do { try task.run() } catch { alert("Could not start screencapture", info: error.localizedDescription) }
    }

    private func captured(_ temp: URL, _ mode: CaptureMode) {
        guard FileManager.default.fileExists(atPath: temp.path) else { return }   // Esc leaves no file
        let saved = mode == .text ? nil : History.add(fileAt: temp)   // text-only captures are not kept
        defer { try? FileManager.default.removeItem(at: temp) }   // only left behind if History.add failed
        guard let image = Self.load(saved ?? temp) else { return }

        switch mode {
        case .edit:
            EditorWindow.show(image, historyURL: saved)
        case .quickSave:
            let scale: CGFloat = Prefs.exportAt1x ? 0.5 : 1
            guard let out = Renderer.render(image, style: Prefs.style, scale: scale) else { return }
            Exporter.copy(out)
            let file = Exporter.file(in: Prefs.saveFolder, Prefs.format)
            let ok = Exporter.write(out, to: file, format: Prefs.format)
            Toast.show(image: out, text: ok ? "Saved to \(file.deletingLastPathComponent().lastPathComponent) and copied\nClick to edit" : "Save failed (copied)") {
                EditorWindow.show(image, historyURL: saved)
            }
        case .copy:
            Exporter.copy(image)
            Toast.show(image: image, text: "Copied\nClick to edit") { EditorWindow.show(image, historyURL: saved) }
        case .pin:
            Pin.show(image)
        case .text:
            Task {
                let scan = await Task.detached { Redactor.scan(image) }.value
                let text = ([scan.text] + scan.codes).filter { !$0.isEmpty }.joined(separator: "\n")
                guard !text.isEmpty else { Toast.show(text: "No text found"); return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                TextHistory.add(text)
                Toast.show(text: "Copied \(text.split(separator: "\n").count) line(s) of text")
            }
        }
    }

    /// `screencapture -R` takes global coordinates: top-left origin at the main display.
    private static func screenUnderMouse() -> [String] {
        let mouse = NSEvent.mouseLocation
        guard let main = NSScreen.screens.first,
              let f = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })?.frame else { return [] }
        return ["-R", "\(Int(f.minX)),\(Int(main.frame.maxY - f.maxY)),\(Int(f.width)),\(Int(f.height))"]
    }

    // MARK: Menu actions

    @objc private func setDelay(_ sender: NSMenuItem) { Prefs.delay = sender.tag }
    @objc private func setFormat(_ sender: NSMenuItem) { Prefs.format = ExportFormat.allCases[sender.tag] }
    @objc private func copySavedText(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        TextHistory.add(text)   // back to the top
    }
    @objc private func clearSavedText() { TextHistory.clear() }
    @objc private func showSaveFolder() { NSWorkspace.shared.open(Prefs.saveFolder) }
    /// Where Quick Save (⌃⌥Q), the overlay's save button and the editor's Save (⌘S) write.
    @objc private func chooseSaveFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Use Folder"
        panel.directoryURL = Prefs.saveFolder
        NSApp.activate()   // menu-bar app: bring the panel to the front
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Prefs.saveFolder = url
    }
    @objc private func showHistoryFolder() {
        try? FileManager.default.createDirectory(at: History.folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(History.folder)
    }

    @objc private func openHistory(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL, let image = Self.load(url) else { return }
        EditorWindow.show(image, historyURL: url)
    }

    @objc func openImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let image = Self.load(url) else { alert("Could not open image", info: url.path); return }
        EditorWindow.show(image)
    }

    // MARK: Helpers

    static func load(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    private static func thumbnail(_ url: URL) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                        kCGImageSourceThumbnailMaxPixelSize: 64] as CFDictionary) else { return nil }
        let image = NSImage(cgImage: cg, size: .zero)
        image.size = NSSize(width: 32 * image.size.width / max(image.size.width, image.size.height),
                            height: 32 * image.size.height / max(image.size.width, image.size.height))
        return image
    }

    /// Login item for this bundle's path (System Settings › General › Login Items lists it too).
    @objc func toggleOpenAtLogin() {
        let app = SMAppService.mainApp
        do {
            if app.status == .enabled { try app.unregister() } else { try app.register() }
        } catch {
            alert("Could not change Open at Login", info: error.localizedDescription)
        }
        if app.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }

    @discardableResult
    private func item(_ menu: NSMenu, _ title: String, _ action: Selector, key: String = "", tag: Int = 0) -> NSMenuItem {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
        if !key.isEmpty { item.keyEquivalentModifierMask = [.control, .option] }   // shows the global hot key
        item.target = self
        item.tag = tag
        return item
    }

    private func submenu(_ menu: NSMenu, _ title: String) -> NSMenu {
        let sub = NSMenu(title: title)
        menu.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = sub
        return sub
    }

    /// Hidden for a menu-bar app, but gives text fields paste, select-all and the emoji picker.
    private static func editMenu() -> NSMenu {
        let main = NSMenu(), edit = NSMenu(title: "Edit")
        main.addItem(withTitle: "Edit", action: nil, keyEquivalent: "").submenu = edit
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let emoji = edit.addItem(withTitle: "Emoji & Symbols", action: #selector(NSApplication.orderFrontCharacterPalette(_:)), keyEquivalent: " ")
        emoji.keyEquivalentModifierMask = [.control, .command]
        return main
    }

    private func alert(_ text: String, info: String) {
        let alert = NSAlert()
        alert.messageText = text
        alert.informativeText = info
        NSApp.activate()
        alert.runModal()
    }
}

// MARK: - Global hot key (Carbon – works without Accessibility permission), from HaloNotch

final class GlobalHotKey {
    private static var nextID: UInt32 = 1
    let id: UInt32
    private(set) var status: OSStatus = noErr   // eventHotKeyExistsErr when another app owns the combo
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private let action: () -> Void

    init(keyCode: UInt32, modifiers: UInt32 = UInt32(controlKey | optionKey), action: @escaping () -> Void) {
        id = Self.nextID
        Self.nextID += 1
        self.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let userData = Unmanaged.passUnretained(self).toOpaque()
        // Every instance installs a handler; each one only answers for its own id and passes the rest on.
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            let hotKey = Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue()
            var pressed = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &pressed)
            guard pressed.id == hotKey.id else { return OSStatus(eventNotHandledErr) }
            hotKey.action()
            return noErr
        }, 1, &spec, userData, &handlerRef)
        status = RegisterEventHotKey(keyCode, modifiers, EventHotKeyID(signature: OSType(0x53_48_50_4C), id: id),   // 'SHPL'
                            GetApplicationEventTarget(), 0, &hotKeyRef)
    }

    deinit {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
    }
}
