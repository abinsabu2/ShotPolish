import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Export

enum ExportFormat: String, CaseIterable, Codable {
    case png = "PNG", jpeg = "JPEG", heic = "HEIC", avif = "AVIF"   // WebP: ImageIO cannot write it

    var type: UTType {
        switch self {
        case .png: .png
        case .jpeg: .jpeg
        case .heic: .heic
        case .avif: UTType("public.avif") ?? .png
        }
    }
    var lossy: Bool { self != .png }
}

enum Exporter {
    static func data(_ image: CGImage, format: ExportFormat, quality: Double) -> Data? {
        var image = image
        if format == .jpeg, image.alphaInfo != .none, image.alphaInfo != .noneSkipLast, image.alphaInfo != .noneSkipFirst,
           let flat = onWhite(image) { image = flat }   // JPEG has no alpha: transparent would turn black
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, format.type.identifier as CFString, 1, nil) else { return nil }
        let options = format.lossy ? [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary : nil
        CGImageDestinationAddImage(dest, image, options)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    static func write(_ image: CGImage, to url: URL, format: ExportFormat) -> Bool {
        guard let data = data(image, format: format, quality: Prefs.quality) else { return false }
        return (try? data.write(to: url)) != nil
    }

    static func copy(_ image: CGImage) {
        let rep = NSBitmapImageRep(cgImage: image)
        let board = NSPasteboard.general
        board.clearContents()
        board.setData(rep.representation(using: .png, properties: [:]), forType: .png)
        board.setData(rep.tiffRepresentation, forType: .tiff)
    }

    /// Free file name in `folder`: names have 1 s resolution, so a second save that second gets " 2" instead of overwriting.
    static func file(in folder: URL, _ format: ExportFormat) -> URL {
        let name = fileName(format) as NSString
        var url = folder.appendingPathComponent(name as String), n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(name.deletingPathExtension) \(n).\(name.pathExtension)")
            n += 1
        }
        return url
    }

    static func fileName(_ format: ExportFormat) -> String {
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return "ShotPolish \(stamp.string(from: Date())).\(format.type.preferredFilenameExtension ?? "png")"
    }

    private static func onWhite(_ image: CGImage) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(rect)
        ctx.draw(image, in: rect)
        return ctx.makeImage()
    }
}

// MARK: - Preferences (no settings window yet: values follow the last choice made)

enum Prefs {
    static var defaults = UserDefaults.standard   // swapped by the selftest

    static var delay: Int {
        get { defaults.integer(forKey: "delay") }
        set { defaults.set(newValue, forKey: "delay") }
    }
    static var format: ExportFormat {
        get { ExportFormat(rawValue: defaults.string(forKey: "format") ?? "") ?? .png }
        set { defaults.set(newValue.rawValue, forKey: "format") }
    }
    static var quality: Double {
        get { defaults.object(forKey: "quality") as? Double ?? 0.85 }
        set { defaults.set(newValue, forKey: "quality") }
    }
    static var exportAt1x: Bool {
        get { defaults.bool(forKey: "exportAt1x") }
        set { defaults.set(newValue, forKey: "exportAt1x") }
    }
    static var saveFolder: URL {
        get { defaults.url(forKey: "saveFolder") ?? FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0] }
        set { defaults.set(newValue, forKey: "saveFolder") }
    }
    static var style: Style {
        get { defaults.data(forKey: "style").flatMap { try? JSONDecoder().decode(Style.self, from: $0) } ?? Style() }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: "style") }
    }
}

// MARK: - History (captures + editable annotations as a JSON sidecar)

struct Edits: Codable, Equatable {
    var annotations: [Annotation]
    var crop: CGRect?
    var style: Style
    var adjust: Adjust
}

/// Recent OCR / QR text, newest first, so it can be copied again from the menu bar. Kept in the app's settings.
enum TextHistory {
    static let keep = 20
    static var recent: [String] { Prefs.defaults.stringArray(forKey: "textHistory") ?? [] }

    static func add(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        Prefs.defaults.set(Array(([text] + recent.filter { $0 != text }).prefix(keep)), forKey: "textHistory")
    }

    static func clear() { Prefs.defaults.removeObject(forKey: "textHistory") }
}

enum History {
    static var folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ShotPolish/History", isDirectory: true)
    static let keep = 30

    /// Moves a fresh capture into history; drops captures beyond `keep`.
    static func add(fileAt temp: URL) -> URL? {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyy-MM-dd'T'HH-mm-ss-SSS"
        let url = folder.appendingPathComponent(stamp.string(from: Date()) + ".png")
        guard (try? FileManager.default.moveItem(at: temp, to: url)) != nil else { return nil }
        for old in recent(.max).dropFirst(keep) {
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.removeItem(at: sidecar(old))
        }
        return url
    }

    static func recent(_ count: Int) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return Array(files.filter { $0.pathExtension == "png" }.sorted { $0.lastPathComponent > $1.lastPathComponent }.prefix(count))
    }

    static func saveEdits(_ edits: Edits, for url: URL) { try? JSONEncoder().encode(edits).write(to: sidecar(url)) }
    static func loadEdits(for url: URL) -> Edits? {
        (try? Data(contentsOf: sidecar(url))).flatMap { try? JSONDecoder().decode(Edits.self, from: $0) }
    }
    private static func sidecar(_ url: URL) -> URL { url.deletingPathExtension().appendingPathExtension("json") }
}

// MARK: - Floating panels: pin to screen, toast

/// Borderless always-on-top panel. Esc closes; optional double-click close and click action.
final class FloatingPanel: NSPanel {
    private static var open: Set<FloatingPanel> = []
    var onClick: (() -> Void)?
    var closesOnDoubleClick = false

    init(size: NSSize, resizable: Bool = false) {
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: resizable ? [.borderless, .nonactivatingPanel, .resizable] : [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        Self.open.insert(self)
    }

    override var canBecomeKey: Bool { true }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .keyDown where event.keyCode == 53: close(); return                                  // Esc
        case .leftMouseDown where closesOnDoubleClick && event.clickCount == 2: close(); return
        case .leftMouseUp where onClick != nil: onClick?(); return
        default: super.sendEvent(event)
        }
    }

    override func close() {
        super.close()
        Self.open.remove(self)
    }
}

enum Pin {
    /// Image floats above all windows; drag to move, double-click or Esc to close.
    @MainActor static func show(_ image: CGImage) {
        let screen = NSScreen.main ?? NSScreen.screens[0]
        var size = NSSize(width: CGFloat(image.width) / screen.backingScaleFactor, height: CGFloat(image.height) / screen.backingScaleFactor)
        let fit = min(1, screen.visibleFrame.width * 0.7 / size.width, screen.visibleFrame.height * 0.7 / size.height)
        size = NSSize(width: size.width * fit, height: size.height * fit)
        let panel = FloatingPanel(size: size, resizable: true)
        panel.isMovableByWindowBackground = true
        panel.closesOnDoubleClick = true
        let view = NSView()
        view.wantsLayer = true
        view.layer?.contents = image
        view.layer?.contentsGravity = .resizeAspect
        panel.contentView = view
        panel.center()
        panel.makeKeyAndOrderFront(nil)
    }
}

enum Toast {
    @MainActor private static var current: FloatingPanel?

    /// Small card in the bottom-right corner; click runs `onClick`.
    @MainActor static func show(image: CGImage? = nil, text: String, seconds: Double = 4, onClick: (() -> Void)? = nil) {
        dismiss()
        let card = VStack(spacing: 8) {
            if let image {
                Image(nsImage: NSImage(cgImage: image, size: .zero)).resizable().aspectRatio(contentMode: .fit)
                    .frame(maxWidth: 226, maxHeight: 140).clipShape(RoundedRectangle(cornerRadius: 6))
            }
            Text(text).font(.callout).multilineTextAlignment(.center)
        }
        .padding(12).frame(width: 250)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        let host = NSHostingView(rootView: card)
        let panel = FloatingPanel(size: host.fittingSize)
        panel.contentView = host
        if let onClick { panel.onClick = { dismiss(); onClick() } }
        let area = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        panel.setFrameOrigin(NSPoint(x: area.maxX - panel.frame.width - 16, y: area.minY + 16))
        panel.orderFrontRegardless()
        current = panel
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            if current === panel { dismiss() }
        }
    }

    @MainActor static func dismiss() {
        current?.close()
        current = nil
    }
}
