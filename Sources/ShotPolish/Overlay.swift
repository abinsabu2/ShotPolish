import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

/// Full-screen selection over frozen displays. All points are AppKit global coordinates.
@MainActor
final class OverlayController: ObservableObject {
    private(set) static var current: OverlayController?

    let screens: [FrozenScreen]
    let windowList: [SnapWindow]
    let mode: CaptureMode
    private let finish: (CGImage, CaptureMode) -> Void

    @Published var selection: CGRect?
    @Published private(set) var hovered: SnapWindow?
    @Published private(set) var mouse: CGPoint?
    @Published private(set) var snapToWindows = true
    @Published private(set) var ratio: CGFloat?
    @Published private(set) var dragging = false

    private var drag: (handle: Handle, anchor: CGPoint, last: CGPoint)?   // handle .none = new selection
    private var downPoint = CGPoint.zero
    private var spaceHeld = false
    private var pickedWindow: SnapWindow?
    private var maps: [Int: EdgeMap] = [:]
    private var windows: [OverlayWindow] = []
    private var escape: GlobalHotKey?
    private var cursorPushed = false
    private var previousApp: NSRunningApplication?   // gets focus back unless the editor opens

    init(screens: [FrozenScreen], windowList: [SnapWindow], mode: CaptureMode, finish: @escaping (CGImage, CaptureMode) -> Void) {
        (self.screens, self.windowList, self.mode, self.finish) = (screens, windowList, mode, finish)
    }

    static func open(screens: [FrozenScreen], windowList: [SnapWindow], mode: CaptureMode, finish: @escaping (CGImage, CaptureMode) -> Void) {
        let overlay = OverlayController(screens: screens, windowList: windowList, mode: mode, finish: finish)
        current = overlay
        overlay.show()
    }

    private func show() {
        windows = screens.map { OverlayWindow(screen: $0, controller: self) }
        windows.forEach { $0.orderFrontRegardless() }
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != getpid() { previousApp = front }
        NSApp.activate()
        (windows.first { $0.frame.contains(NSEvent.mouseLocation) } ?? windows.first)?.makeKey()
        // Esc must work even if macOS refuses to activate us: a global hot key while the overlay is up.
        escape = GlobalHotKey(keyCode: UInt32(kVK_Escape), modifiers: 0) { [weak self] in
            Task { @MainActor in self?.cancel() }   // not inside the Carbon handler that is being removed
        }
        NSCursor.crosshair.push()
        cursorPushed = true
        mouseMoved(to: NSEvent.mouseLocation)
    }

    func cancel() { close(returnFocus: true) }

    /// Scroll capture of the selection; the overlay closes so the page underneath can be scrolled.
    func scrollCapture() {
        guard let rect = selection, rect.width >= 40, rect.height >= 40 else { return }
        let finish = finish
        close(returnFocus: true)
        ScrollSession.start(rect: rect) { finish($0, .edit) }
    }

    private func close(returnFocus: Bool) {
        if returnFocus { previousApp?.activate() }
        escape = nil
        if cursorPushed { NSCursor.pop(); cursorPushed = false }
        windows.forEach { $0.orderOut(nil) }
        windows = []
        if Self.current === self { Self.current = nil }
    }

    // MARK: State for the views

    var pixelSize: CGSize? {
        selection.map { r in
            let s = Geometry.scale(for: r, screens: screens)
            return CGSize(width: (r.width * s).rounded(), height: (r.height * s).rounded())
        }
    }

    /// Magnifier while aiming or drawing, not while moving a finished selection.
    var showsLoupe: Bool { selection == nil || (dragging && drag?.handle != .move) }

    /// The screen whose overlay shows the toolbar: below the selection, else under its center.
    var toolbarScreen: CGRect? {
        guard let r = selection, mode == .edit, !dragging else { return nil }
        let below = CGPoint(x: r.midX, y: r.minY), center = CGPoint(x: r.midX, y: r.midY)
        return (screens.first { $0.frame.contains(below) } ?? screens.first { $0.frame.contains(center) } ?? screens.first { $0.frame.intersects(r) })?.frame
    }

    // MARK: Mouse

    func mouseMoved(to p: CGPoint) {
        mouse = p
        hovered = selection == nil && snapToWindows ? Geometry.window(at: p, in: windowList) : nil
    }

    func mouseDown(at p: CGPoint, flags: NSEvent.ModifierFlags, clicks: Int) {
        downPoint = p
        if clicks == 2, let r = selection, r.contains(p) { confirm(); return }
        if mode == .edit, let r = selection {
            let handle = Geometry.handle(at: p, of: r, tolerance: 6)
            if handle != .none { drag = (handle, p, p); dragging = true; return }
        }
        drag = (.none, snapped(p, flags), p)
        pickedWindow = nil
        dragging = true
    }

    func mouseDragged(to p: CGPoint, flags: NSEvent.ModifierFlags) {
        mouse = p
        guard var d = drag else { return }
        let lock: CGFloat? = flags.contains(.shift) ? 1 : ratio
        let dx = p.x - d.last.x, dy = p.y - d.last.y
        switch d.handle {
        case .none where spaceHeld:   // Space held: move the selection being drawn
            d.anchor = CGPoint(x: d.anchor.x + dx, y: d.anchor.y + dy)
            selection = selection?.offsetBy(dx: dx, dy: dy)
        case .none:
            if hypot(p.x - downPoint.x, p.y - downPoint.y) >= 4 {
                selection = Geometry.rect(from: d.anchor, to: snapped(p, flags), ratio: lock)
                hovered = nil
            }
        case .move:
            selection = selection?.offsetBy(dx: dx, dy: dy)
        default:
            if let r = selection { selection = Geometry.resize(r, d.handle, to: snapped(p, flags), ratio: lock) }
        }
        d.last = p
        drag = d
    }

    func mouseUp(at p: CGPoint) {
        guard let d = drag else { return }
        drag = nil
        dragging = false
        if d.handle == .none && hypot(p.x - downPoint.x, p.y - downPoint.y) < 4 {
            // A click, not a drag: capture the window under the cursor.
            guard snapToWindows, let window = Geometry.window(at: p, in: windowList) else { return }
            selection = window.frame
            pickedWindow = window
            confirm()
        } else if mode != .edit {
            confirm()   // text / quick save: no adjusting step
        }
    }

    // MARK: Keys (Esc also arrives as a hot key)

    func key(_ event: NSEvent) -> Bool {
        let command = event.modifierFlags.contains(.command), step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
        switch Int(event.keyCode) {
        case kVK_Escape: cancel()
        case kVK_Return, kVK_ANSI_KeypadEnter: confirm()
        case kVK_Tab: snapToWindows.toggle(); if let m = mouse { mouseMoved(to: m) }
        case kVK_Space: spaceHeld = true
        case kVK_LeftArrow: selection = selection?.offsetBy(dx: -step, dy: 0)
        case kVK_RightArrow: selection = selection?.offsetBy(dx: step, dy: 0)
        case kVK_UpArrow: selection = selection?.offsetBy(dx: 0, dy: step)
        case kVK_DownArrow: selection = selection?.offsetBy(dx: 0, dy: -step)
        case kVK_ANSI_C where command: confirm(as: .copy)
        case kVK_ANSI_A where command: selectScreen()
        case kVK_ANSI_F where !command: selectScreen(); confirm()
        case kVK_ANSI_S where !command: scrollCapture()
        default: return false
        }
        return true
    }

    func keyUp(_ event: NSEvent) { if Int(event.keyCode) == kVK_Space { spaceHeld = false } }

    private func selectScreen() {
        let p = mouse ?? NSEvent.mouseLocation
        selection = (screens.first { $0.frame.contains(p) } ?? screens.first)?.frame
        pickedWindow = nil
    }

    // MARK: Toolbar

    func setRatio(_ r: CGFloat?) {
        ratio = r
        guard let r, let s = selection else { return }
        selection = CGRect(x: s.minX, y: s.maxY - s.width / r, width: s.width, height: s.width / r)   // keeps the top edge
    }

    func setPixelSize(_ size: CGSize) {
        let s = selection ?? CGRect(origin: mouse ?? .zero, size: .zero)
        let scale = Geometry.scale(for: s, screens: screens)
        let w = size.width / scale, h = size.height / scale
        selection = CGRect(x: s.midX - w / 2, y: s.midY - h / 2, width: w, height: h)
        ratio = nil
        pickedWindow = nil
    }

    func confirm(as action: CaptureMode? = nil) {
        guard let rect = selection?.standardized, rect.width >= 2, rect.height >= 2 else { return }
        let mode = action ?? mode, picked = pickedWindow, screens = screens, finish = finish
        close(returnFocus: mode != .edit)
        if let picked, picked.frame == rect {
            Task { @MainActor in
                let exact = await ScreenGrabber.window(picked.id, scale: Geometry.scale(for: rect, screens: screens))
                if let image = exact ?? Geometry.crop(rect, from: screens) { finish(image, mode) }
            }
        } else if let image = Geometry.crop(rect, from: screens) {
            finish(image, mode)
        }
    }

    private func snapped(_ p: CGPoint, _ flags: NSEvent.ModifierFlags) -> CGPoint {
        guard !flags.contains(.option), let i = screens.firstIndex(where: { $0.frame.contains(p) }) else { return p }   // ⌥ bypasses
        if maps[i] == nil { maps[i] = EdgeMap(screens[i]) }
        guard let map = maps[i] else { return p }
        return CGPoint(x: map.snapX(p.x, near: p.y), y: map.snapY(p.y, near: p.x))
    }
}

// MARK: - Windows and drawing

final class OverlayWindow: NSWindow {
    init(screen: FrozenScreen, controller: OverlayController) {
        super.init(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isReleasedWhenClosed = false
        hasShadow = false
        acceptsMouseMovedEvents = true
        let view = OverlayView(screen: screen, controller: controller)
        contentView = view
        setFrame(screen.frame, display: false)
        makeFirstResponder(view)
    }

    override var canBecomeKey: Bool { true }
}

/// Frozen screen as layer contents (composited once on the GPU); dimming, outline and handles are shape layers.
/// Only the small loupe and size label are drawn on the CPU, so mouse moves stay cheap on 5K/6K displays.
final class OverlayView: NSView {
    let screen: FrozenScreen
    private unowned let controller: OverlayController
    private var observer: AnyCancellable?
    private let dim = CAShapeLayer(), outline = CAShapeLayer(), knobs = CAShapeLayer()
    private let loupe: LoupeView
    private let label = LabelView()
    private var toolbar: NSView?

    init(screen: FrozenScreen, controller: OverlayController) {
        self.screen = screen
        self.controller = controller
        loupe = LoupeView(screen: screen)
        super.init(frame: CGRect(origin: .zero, size: screen.frame.size))
        wantsLayer = true
        let shapes = PassThroughView(frame: bounds)
        shapes.autoresizingMask = [.width, .height]
        shapes.layer = CALayer()   // layer-hosting: the view owns these sublayers
        shapes.wantsLayer = true
        dim.fillRule = .evenOdd
        dim.fillColor = CGColor(gray: 0, alpha: 0.4)
        outline.fillColor = nil
        knobs.fillColor = CGColor(gray: 1, alpha: 1)
        knobs.strokeColor = CGColor(gray: 0.3, alpha: 1)
        knobs.lineWidth = 1
        [dim, outline, knobs].forEach { shapes.layer!.addSublayer($0) }
        addSubview(shapes)
        addSubview(loupe)
        addSubview(label)
        if controller.mode == .edit {
            let host = FirstMouseHostingView(rootView: OverlayToolbar(controller: controller))
            host.isHidden = true
            addSubview(host)
            toolbar = host
        }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self))
        observer = controller.objectWillChange.sink { [weak self] _ in
            Task { @MainActor in self?.refresh() }   // objectWillChange fires before the new value is set
        }
        refresh()
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.contents = screen.image }

    private func local(_ r: CGRect) -> CGRect { r.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY) }

    func refresh() {
        let selection = controller.selection.map(local)
        let focus = selection ?? controller.hovered.map { local($0.frame) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let shade = CGMutablePath()
        shade.addRect(bounds)
        if let focus { shade.addRect(focus) }
        dim.path = shade
        if let selection {
            outline.path = CGPath(rect: selection.insetBy(dx: -0.5, dy: -0.5), transform: nil)
            outline.strokeColor = CGColor(gray: 1, alpha: 1)
            outline.lineWidth = 1
        } else if let focus {
            outline.path = CGPath(rect: focus.insetBy(dx: 1.5, dy: 1.5), transform: nil)
            outline.strokeColor = NSColor.controlAccentColor.cgColor
            outline.lineWidth = 3
        } else {
            outline.path = nil
        }
        if let r = selection, controller.mode == .edit, !controller.dragging {
            let handles = CGMutablePath()
            for x in [r.minX, r.midX, r.maxX] {
                for y in [r.minY, r.midY, r.maxY] where !(x == r.midX && y == r.midY) {
                    handles.addRect(CGRect(x: x - 4, y: y - 4, width: 8, height: 8))
                }
            }
            knobs.path = handles
        } else {
            knobs.path = nil
        }
        CATransaction.commit()

        if let r = selection, controller.toolbarScreen == nil, let size = controller.pixelSize, bounds.intersects(r) {
            label.text = "\(Int(size.width)) × \(Int(size.height))"
            let above = r.maxY + label.frame.height + 6 < bounds.height
            label.setFrameOrigin(CGPoint(x: max(4, r.minX), y: above ? r.maxY + 6 : r.maxY - label.frame.height - 6))
            label.isHidden = false
        } else {
            label.isHidden = true
        }

        if controller.showsLoupe, let m = controller.mouse, screen.frame.contains(m) {
            let p = CGPoint(x: m.x - screen.frame.minX, y: m.y - screen.frame.minY), size = LoupeView.size
            var origin = CGPoint(x: p.x + 20, y: p.y - 20 - size.height)
            if origin.x + size.width > bounds.width { origin.x = p.x - 20 - size.width }
            if origin.y < 0 { origin.y = p.y + 20 }
            loupe.frame = CGRect(origin: origin, size: size)
            loupe.aim(at: p, screenHeight: bounds.height)
            loupe.isHidden = false
        } else {
            loupe.isHidden = true
        }

        guard let toolbar else { return }
        toolbar.isHidden = controller.toolbarScreen != screen.frame
        guard !toolbar.isHidden, let r = selection else { return }
        let size = toolbar.fittingSize
        var origin = CGPoint(x: r.midX - size.width / 2, y: r.minY - size.height - 10)
        if origin.y < 8 { origin.y = r.maxY + 10 }                                         // no room below: above
        if origin.y + size.height > bounds.height - 8 { origin.y = max(8, r.minY + 10) }   // no room above: inside
        origin.x = min(max(8, origin.x), bounds.width - size.width - 8)
        toolbar.frame = CGRect(origin: origin, size: size)
    }

    private func global(_ event: NSEvent) -> CGPoint { window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow }

    override func mouseMoved(with event: NSEvent) { controller.mouseMoved(to: global(event)) }
    override func mouseDown(with event: NSEvent) { controller.mouseDown(at: global(event), flags: event.modifierFlags, clicks: event.clickCount) }
    override func mouseDragged(with event: NSEvent) { controller.mouseDragged(to: global(event), flags: event.modifierFlags) }
    override func mouseUp(with event: NSEvent) { controller.mouseUp(at: global(event)) }
    override func rightMouseDown(with event: NSEvent) { controller.cancel() }
    override func keyDown(with event: NSEvent) { if !controller.key(event) { super.keyDown(with: event) } }
    override func keyUp(with event: NSEvent) { controller.keyUp(event) }
}

/// Decoration only: clicks go to the overlay view underneath.
class PassThroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 11 × 11 frozen pixels at 10×, with position (points from the screen's top-left) and color.
final class LoupeView: PassThroughView {
    static let size = CGSize(width: 110, height: 132)
    private let screen: FrozenScreen
    private var point = CGPoint.zero, screenHeight: CGFloat = 0

    init(screen: FrozenScreen) {
        self.screen = screen
        super.init(frame: CGRect(origin: .zero, size: Self.size))
        isHidden = true
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    func aim(at p: CGPoint, screenHeight: CGFloat) {
        (point, self.screenHeight) = (p, screenHeight)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let s = screen.scale, n = 11, zoom: CGFloat = 10, side = CGFloat(n) * zoom
        let px = Int(point.x * s), py = Int((screenHeight - point.y) * s)
        let image = CGRect(x: 0, y: bounds.height - side, width: side, height: side)
        ctx.addPath(CGPath(roundedRect: bounds, cornerWidth: 8, cornerHeight: 8, transform: nil))
        ctx.clip()
        ctx.setFillColor(CGColor(gray: 0.1, alpha: 0.92))
        ctx.fill(bounds)
        if let crop = screen.image.cropping(to: CGRect(x: px - n / 2, y: py - n / 2, width: n, height: n)) {
            ctx.interpolationQuality = .none
            ctx.draw(crop, in: CGRect(x: 0, y: image.maxY - CGFloat(crop.height) * zoom, width: CGFloat(crop.width) * zoom, height: CGFloat(crop.height) * zoom))
        }
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.9))
        ctx.setLineWidth(1.5)
        ctx.stroke(CGRect(x: image.midX - zoom / 2, y: image.midY - zoom / 2, width: zoom, height: zoom))
        let hex = Filters.pixel(screen.image, at: CGPoint(x: px, y: py))?.hex ?? ""
        NSAttributedString(string: "\(Int(point.x)), \(Int(screenHeight - point.y))   \(hex)",
                           attributes: [.font: NSFont.monospacedSystemFont(ofSize: 10, weight: .medium), .foregroundColor: NSColor.white])
            .draw(at: CGPoint(x: 7, y: 5))
    }
}

/// Pixel size pill shown while drawing a selection.
final class LabelView: PassThroughView {
    private static let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
                                                                    .foregroundColor: NSColor.white]
    var text = "" {
        didSet {
            guard text != oldValue else { return }
            let size = NSAttributedString(string: text, attributes: Self.attributes).size()
            setFrameSize(CGSize(width: size.width + 14, height: size.height + 6))
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 0, alpha: 0.75).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
        NSAttributedString(string: text, attributes: Self.attributes).draw(at: CGPoint(x: 7, y: 3))
    }
}

/// Buttons work on the first click even before the overlay window is key.
final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Size, aspect and resolution presets plus actions, under the selection (Edit mode). No pop-up menus:
/// they would open below the screen-saver-level overlay.
struct OverlayToolbar: View {
    @ObservedObject var controller: OverlayController

    private static let ratios: [(String, CGFloat?)] = [("Free", nil), ("1:1", 1), ("4:3", 4.0 / 3), ("3:2", 1.5), ("16:9", 16.0 / 9), ("9:16", 9.0 / 16)]
    private static let sizes: [(String, CGSize)] = [("720p", CGSize(width: 1280, height: 720)), ("1080p", CGSize(width: 1920, height: 1080)),
                                                    ("1080²", CGSize(width: 1080, height: 1080)), ("800×600", CGSize(width: 800, height: 600))]

    var body: some View {
        HStack(spacing: 8) {
            Text(verbatim: controller.pixelSize.map { "\(Int($0.width)) × \(Int($0.height))" } ?? "").monospacedDigit().frame(minWidth: 88)
            Divider().frame(height: 16)
            ForEach(Self.ratios.indices, id: \.self) { i in
                chip(Self.ratios[i].0, on: controller.ratio == Self.ratios[i].1) { controller.setRatio(Self.ratios[i].1) }
            }
            Divider().frame(height: 16)
            ForEach(Self.sizes.indices, id: \.self) { i in
                chip(Self.sizes[i].0, on: controller.pixelSize == Self.sizes[i].1) { controller.setPixelSize(Self.sizes[i].1) }
            }
            Divider().frame(height: 16)
            icon("text.viewfinder") { controller.confirm(as: .text) }
            icon("square.and.arrow.down") { controller.confirm(as: .quickSave) }
            icon("pin") { controller.confirm(as: .pin) }
            icon("scroll") { controller.scrollCapture() }
            icon("doc.on.doc") { controller.confirm(as: .copy) }
            Button("Edit") { controller.confirm() }.buttonStyle(.borderedProminent)
            icon("xmark") { controller.cancel() }
        }
        .font(.system(size: 12, weight: .medium))
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(Color.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 10))
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }

    private func chip(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).padding(.horizontal, 6).padding(.vertical, 3)
                .background(on ? Color.accentColor : Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
        }.buttonStyle(.plain)
    }

    private func icon(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 22, height: 20) }.buttonStyle(.plain)
    }
}
