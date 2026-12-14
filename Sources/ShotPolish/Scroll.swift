import AppKit
import Carbon.HIToolbox
import ScreenCaptureKit
import SwiftUI

/// Joins frames of one scrolling area. Rows are hashed with the right edge left out (overlay scrollbars come and go);
/// rows that stay put between two frames are a sticky header/footer; the middle band is matched to find how far the
/// content moved, and only the new rows are appended.
struct ScrollStitcher {
    enum Step: Equatable { case added(Int), same, lost, full }
    static let maxHeight = 30_000

    private let width: Int, rows: Int, ignoreRight: Int
    private let first: CGImage
    private var last: (image: CGImage, hashes: [UInt64], uniform: [Bool])
    private var edges: (header: Int, footer: Int)?
    private var slices: [CGImage] = []   // copies of just the new rows, so whole frames are not kept
    private(set) var height: Int

    init?(first: CGImage, ignoreRight: Int) {
        guard let h = Self.hash(first, ignoreRight: ignoreRight) else { return nil }
        (width, rows, self.ignoreRight, self.first, height) = (first.width, first.height, ignoreRight, first, first.height)
        last = (first, h.hashes, h.uniform)
    }

    mutating func add(_ frame: CGImage) -> Step {
        guard frame.width == width, frame.height == rows, let next = Self.hash(frame, ignoreRight: ignoreRight) else { return .lost }
        if next.hashes == last.hashes { return .same }
        let (header, footer) = edges ?? Self.edges(last.hashes, next.hashes, limit: rows / 3)
        let top = header, bottom = rows - footer, minOverlap = max(8, (bottom - top) / 5)
        var best: (dy: Int, score: Double)?
        if bottom - top > minOverlap {
            for dy in 1...(bottom - top - minOverlap) {
                var checked = 0, same = 0
                for i in top..<(bottom - dy) where !next.uniform[i] {   // blank rows match anywhere
                    checked += 1
                    if last.hashes[i + dy] == next.hashes[i] { same += 1 }
                }
                guard checked >= 8 else { continue }
                let score = Double(same) / Double(checked)
                if score > (best?.score ?? 0.9) { best = (dy, score) }   // ties keep the smaller move
            }
        }
        guard let dy = best?.dy else { return .lost }   // scrolled up, or too far for an overlap
        guard height + dy <= Self.maxHeight, let slice = Self.copy(frame, from: bottom - dy, count: dy) else { return .full }
        edges = (header, footer)
        slices.append(slice)
        height += dy
        last = (frame, next.hashes, next.uniform)
        return .added(dy)
    }

    /// First frame without its footer, the new rows, then the last frame's footer.
    func image() -> CGImage? {
        let footer = edges?.footer ?? 0
        let parts = ([Self.copy(first, from: 0, count: rows - footer)] + slices + [Self.copy(last.image, from: rows - footer, count: footer)]).compactMap { $0 }
        guard let ctx = Self.context(width, height) else { return nil }
        var y = 0
        for part in parts {
            ctx.draw(part, in: CGRect(x: 0, y: height - y - part.height, width: width, height: part.height))
            y += part.height
        }
        return ctx.makeImage()
    }

    private static func edges(_ a: [UInt64], _ b: [UInt64], limit: Int) -> (Int, Int) {
        var header = 0, footer = 0
        while header < limit, a[header] == b[header] { header += 1 }
        while footer < limit, a[a.count - 1 - footer] == b[b.count - 1 - footer] { footer += 1 }
        return (header, footer)
    }

    private static func context(_ w: Int, _ h: Int) -> CGContext? {
        CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    private static func copy(_ image: CGImage, from: Int, count: Int) -> CGImage? {
        guard count > 0, let part = image.cropping(to: CGRect(x: 0, y: from, width: image.width, height: count)),
              let ctx = context(image.width, count) else { return nil }
        ctx.draw(part, in: CGRect(x: 0, y: 0, width: image.width, height: count))
        return ctx.makeImage()
    }

    /// FNV-1a per row (row 0 = top) and whether the row is one flat color.
    private static func hash(_ image: CGImage, ignoreRight: Int) -> (hashes: [UInt64], uniform: [Bool])? {
        let w = image.width, h = image.height, used = max(1, w - ignoreRight)
        guard let ctx = context(w, h) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let pixels = ctx.data?.bindMemory(to: UInt32.self, capacity: w * h) else { return nil }
        var hashes = [UInt64](repeating: 0, count: h), uniform = [Bool](repeating: true, count: h)
        for y in 0..<h {
            let row = pixels + y * w, first = row[0]
            var hash: UInt64 = 0xcbf29ce484222325, flat = true
            for x in 0..<used {
                hash = (hash ^ UInt64(row[x])) &* 0x100000001b3
                if row[x] != first { flat = false }
            }
            (hashes[y], uniform[y]) = (hash, flat)
        }
        return (hashes, uniform)
    }
}

extension Geometry {
    /// Global AppKit rect → ScreenCaptureKit `sourceRect`: points in the display's own space, top-left origin.
    static func displayLocal(_ r: CGRect, in display: CGRect) -> CGRect {
        CGRect(x: r.minX - display.minX, y: display.maxY - r.maxY, width: r.width, height: r.height)
    }
}

/// Scroll capture of a fixed area: the user scrolls, the area is grabbed ~4×/s and stitched; Done opens the result.
/// ponytail: the user scrolls by hand; auto-scroll (posting scroll events) needs Accessibility permission.
@MainActor
final class ScrollSession: ObservableObject {
    static var current: ScrollSession?
    @Published private(set) var height = 0
    @Published private(set) var note = "Scroll down slowly"
    private let rect: CGRect
    private let finish: (CGImage) -> Void
    private var stitcher: ScrollStitcher?
    private var windows: [NSWindow] = []
    private var escape: GlobalHotKey?
    private var running = true, keep = false

    private init(rect: CGRect, finish: @escaping (CGImage) -> Void) {
        self.rect = rect
        self.finish = finish
    }

    /// The area is clipped to the display that holds its center.
    static func start(rect: CGRect, finish: @escaping (CGImage) -> Void) {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        guard current == nil, let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) else { return }
        let session = ScrollSession(rect: rect.intersection(screen.frame), finish: finish)
        current = session
        session.show(on: screen)
        Task { await session.run(on: screen) }
    }

    func stop(keep: Bool) {
        guard running else { return }
        (running, self.keep) = (false, keep)
        escape = nil
        windows.forEach { $0.orderOut(nil) }
        windows = []
    }

    private func show(on screen: NSScreen) {
        let border = NSWindow(contentRect: rect.insetBy(dx: -3, dy: -3), styleMask: .borderless, backing: .buffered, defer: false)
        let outline = NSView()
        outline.wantsLayer = true
        outline.layer?.borderColor = NSColor.controlAccentColor.cgColor
        outline.layer?.borderWidth = 2
        border.contentView = outline
        border.ignoresMouseEvents = true   // scrolling goes to the app underneath

        let bar = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let host = FirstMouseHostingView(rootView: ScrollBar(session: self))
        bar.contentView = host
        let size = host.fittingSize, visible = screen.visibleFrame
        var origin = CGPoint(x: rect.midX - size.width / 2, y: rect.minY - size.height - 12)   // below, else above, else inside
        if origin.y < visible.minY { origin.y = rect.maxY + 12 }
        if origin.y + size.height > visible.maxY { origin.y = rect.minY + 12 }
        origin.x = min(max(visible.minX + 8, origin.x), visible.maxX - size.width - 8)
        bar.setFrame(CGRect(origin: origin, size: size), display: true)

        for window in [border, bar] {
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.level = .screenSaver
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            window.orderFrontRegardless()
        }
        windows = [border, bar]
        escape = GlobalHotKey(keyCode: UInt32(kVK_Escape), modifiers: 0) { [weak self] in
            Task { @MainActor in self?.stop(keep: false) }
        }
    }

    private func run(on screen: NSScreen) async {
        defer { Self.current = nil }
        do {
            try? await Task.sleep(for: .milliseconds(150))   // our windows must reach the window server to be left out
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
            guard let display = content.displays.first(where: { $0.displayID == number }) else { throw CocoaError(.featureUnsupported) }
            let filter = SCContentFilter(display: display, excludingWindows: content.windows.filter { $0.owningApplication?.processID == getpid() })
            let config = SCStreamConfiguration()
            config.sourceRect = Geometry.displayLocal(rect, in: screen.frame)
            config.width = Int(rect.width * screen.backingScaleFactor)
            config.height = Int(rect.height * screen.backingScaleFactor)
            config.showsCursor = false
            config.captureResolution = .best
            let ignore = Int(24 * screen.backingScaleFactor)
            while running || keep {
                let last = !running   // one more grab after Done
                // ponytail: hashing runs on the main actor (~20 ms for a 6K-wide area); move it off if large areas stutter.
                feed(try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config), ignore: ignore)
                if last { break }
                try? await Task.sleep(for: .milliseconds(250))
            }
        } catch {
            stop(keep: true)
            Toast.show(text: "Scroll capture stopped: \(error.localizedDescription)")
        }
        if keep, let image = stitcher?.image() { finish(image) }
    }

    private func feed(_ frame: CGImage, ignore: Int) {
        guard stitcher != nil else {
            stitcher = ScrollStitcher(first: frame, ignoreRight: ignore)
            height = frame.height
            return
        }
        switch stitcher!.add(frame) {
        case .added: note = "Keep scrolling"
        case .same: break
        case .lost: note = "Too fast: scroll back up a little"
        case .full: note = "Maximum length reached"; stop(keep: true)
        }
        height = stitcher!.height
    }
}

/// Controls under the area while scrolling.
struct ScrollBar: View {
    @ObservedObject var session: ScrollSession

    var body: some View {
        HStack(spacing: 10) {
            Text(session.note).frame(minWidth: 190, alignment: .leading)
            Text(verbatim: "\(session.height) px").monospacedDigit().foregroundStyle(.secondary)
            Button("Cancel") { session.stop(keep: false) }
            Button("Done") { session.stop(keep: true) }.buttonStyle(.borderedProminent)
        }
        .font(.system(size: 12, weight: .medium))
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .environment(\.colorScheme, .dark)
    }
}
