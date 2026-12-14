import AppKit
import ScreenCaptureKit

/// What happens to a finished capture.
enum CaptureMode { case edit, text, quickSave, copy, pin }

/// One display, frozen when the overlay opened.
struct FrozenScreen {
    let frame: CGRect      // AppKit global points, bottom-left origin
    let image: CGImage     // pixels, top-left origin
    var scale: CGFloat { CGFloat(image.width) / frame.width }
}

struct SnapWindow: Equatable {
    let id: CGWindowID
    let frame: CGRect      // AppKit global points
}

enum Handle { case none, move, left, right, top, bottom, topLeft, topRight, bottomLeft, bottomRight }

/// Pure geometry for the overlay: AppKit global points ↔ frozen pixels, selection shapes.
enum Geometry {
    /// CG window bounds (top-left origin on the primary screen) → AppKit global (bottom-left origin).
    static func appKit(fromCG r: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

    /// Pixel rect (top-left origin) of the part of `rect` that lies on `screen`.
    static func pixelRect(_ rect: CGRect, on screen: FrozenScreen) -> CGRect {
        let r = rect.intersection(screen.frame), s = screen.scale
        return CGRect(x: (r.minX - screen.frame.minX) * s, y: (screen.frame.maxY - r.maxY) * s, width: r.width * s, height: r.height * s).integral
    }

    /// Output scale for `rect`: the sharpest display it touches.
    static func scale(for rect: CGRect, screens: [FrozenScreen]) -> CGFloat {
        screens.filter { $0.frame.intersects(rect) }.map(\.scale).max() ?? screens.first?.scale ?? 1
    }

    /// `rect` (AppKit global points) cut out of the frozen screens; stitched when it spans displays.
    static func crop(_ rect: CGRect, from screens: [FrozenScreen]) -> CGImage? {
        let parts = screens.filter { $0.frame.intersects(rect) }
        guard !parts.isEmpty, rect.width >= 1, rect.height >= 1 else { return nil }
        if parts.count == 1, parts[0].frame.contains(rect) { return parts[0].image.cropping(to: pixelRect(rect, on: parts[0])) }
        let scale = scale(for: rect, screens: screens)
        guard let ctx = CGContext(data: nil, width: Int((rect.width * scale).rounded()), height: Int((rect.height * scale).rounded()),
                                  bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        for screen in parts {
            let r = rect.intersection(screen.frame)
            guard let piece = screen.image.cropping(to: pixelRect(r, on: screen)) else { continue }
            ctx.draw(piece, in: CGRect(x: (r.minX - rect.minX) * scale, y: (r.minY - rect.minY) * scale, width: r.width * scale, height: r.height * scale))
        }
        return ctx.makeImage()
    }

    /// On-screen app windows, front to back. Bounds need no Screen Recording permission.
    static func windows(primaryHeight: CGFloat) -> [SnapWindow] {
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return info.compactMap { w in
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  (w[kCGWindowOwnerPID as String] as? Int32) != getpid(),
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let id = w[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: bounds), r.width >= 40, r.height >= 40 else { return nil }
            return SnapWindow(id: id, frame: appKit(fromCG: r, primaryHeight: primaryHeight))
        }
    }

    static func window(at p: CGPoint, in list: [SnapWindow]) -> SnapWindow? { list.first { $0.frame.contains(p) } }

    /// Rect from a fixed anchor to `p`; with `ratio` (width / height) it grows to cover the cursor.
    static func rect(from a: CGPoint, to p: CGPoint, ratio: CGFloat?) -> CGRect {
        var w = abs(p.x - a.x), h = abs(p.y - a.y)
        if let ratio {
            if w < h * ratio { w = h * ratio } else { h = w / ratio }
        }
        return CGRect(x: p.x >= a.x ? a.x : a.x - w, y: p.y >= a.y ? a.y : a.y - h, width: w, height: h)
    }

    static func handle(at p: CGPoint, of r: CGRect, tolerance t: CGFloat) -> Handle {
        guard p.x >= r.minX - t, p.x <= r.maxX + t, p.y >= r.minY - t, p.y <= r.maxY + t else { return .none }
        let left = abs(p.x - r.minX) <= t, right = abs(p.x - r.maxX) <= t
        let bottom = abs(p.y - r.minY) <= t, top = abs(p.y - r.maxY) <= t
        if top && left { return .topLeft }
        if top && right { return .topRight }
        if bottom && left { return .bottomLeft }
        if bottom && right { return .bottomRight }
        if left { return .left }
        if right { return .right }
        if top { return .top }
        if bottom { return .bottom }
        return r.contains(p) ? .move : .none
    }

    /// Drags one handle to `p`; the opposite side stays put. Corners keep `ratio`, sides do not.
    static func resize(_ r: CGRect, _ handle: Handle, to p: CGPoint, ratio: CGFloat?) -> CGRect {
        switch handle {
        case .topLeft: rect(from: CGPoint(x: r.maxX, y: r.minY), to: p, ratio: ratio)
        case .topRight: rect(from: CGPoint(x: r.minX, y: r.minY), to: p, ratio: ratio)
        case .bottomLeft: rect(from: CGPoint(x: r.maxX, y: r.maxY), to: p, ratio: ratio)
        case .bottomRight: rect(from: CGPoint(x: r.minX, y: r.maxY), to: p, ratio: ratio)
        case .left: rect(from: CGPoint(x: r.maxX, y: r.minY), to: CGPoint(x: p.x, y: r.maxY), ratio: nil)
        case .right: rect(from: CGPoint(x: r.minX, y: r.minY), to: CGPoint(x: p.x, y: r.maxY), ratio: nil)
        case .top: rect(from: CGPoint(x: r.minX, y: r.minY), to: CGPoint(x: r.maxX, y: p.y), ratio: nil)
        case .bottom: rect(from: CGPoint(x: r.minX, y: r.maxY), to: CGPoint(x: r.maxX, y: p.y), ratio: nil)
        case .move, .none: r
        }
    }
}

/// Luminance of one frozen screen, for snapping selection edges to UI lines and window borders.
struct EdgeMap {
    let screen: FrozenScreen
    private let width: Int, height: Int
    private let luma: [UInt8]
    private let threshold = 24   // mean brightness jump (0…255) that counts as an edge

    init?(_ screen: FrozenScreen) {
        let w = screen.image.width, h = screen.image.height
        var luma = [UInt8](repeating: 0, count: w * h)
        let ok = luma.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.draw(screen.image, in: CGRect(x: 0, y: 0, width: w, height: h))   // row 0 = top
            return true
        }
        guard ok else { return nil }
        (self.screen, width, height, self.luma) = (screen, w, h, luma)
    }

    /// Global `x` moved to the strongest vertical edge within `radius` points, judged on the rows around global `y`.
    func snapX(_ x: CGFloat, near y: CGFloat, radius: CGFloat = 8) -> CGFloat {
        let s = screen.scale
        let col = Int(((x - screen.frame.minX) * s).rounded()), row = Int(((screen.frame.maxY - y) * s).rounded())
        guard let c = strongest(around: col, radius: Int(radius * s), limit: width, span: lines(row, height), edge: { c, r in
            abs(Int(luma[r * width + c]) - Int(luma[r * width + c - 1]))
        }) else { return x }
        return screen.frame.minX + CGFloat(c) / s
    }

    /// Global `y` moved to the strongest horizontal edge within `radius` points, judged on the columns around global `x`.
    func snapY(_ y: CGFloat, near x: CGFloat, radius: CGFloat = 8) -> CGFloat {
        let s = screen.scale
        let row = Int(((screen.frame.maxY - y) * s).rounded()), col = Int(((x - screen.frame.minX) * s).rounded())
        guard let r = strongest(around: row, radius: Int(radius * s), limit: height, span: lines(col, width), edge: { r, c in
            abs(Int(luma[r * width + c]) - Int(luma[(r - 1) * width + c]))
        }) else { return y }
        return screen.frame.maxY - CGFloat(r) / s
    }

    /// ±30 pt of lines around `center`, sampled.
    private func lines(_ center: Int, _ limit: Int) -> [Int] {
        let span = Int(30 * screen.scale)
        let lo = max(0, center - span), hi = min(limit - 1, center + span)
        guard lo <= hi else { return [] }
        return Array(stride(from: lo, through: hi, by: max(1, (hi - lo) / 48)))
    }

    private func strongest(around center: Int, radius: Int, limit: Int, span: [Int], edge: (Int, Int) -> Int) -> Int? {
        let lo = max(1, center - radius), hi = min(limit - 1, center + radius)
        guard lo <= hi, !span.isEmpty else { return nil }
        var best: (at: Int, score: Int)?
        for i in lo...hi {
            let score = span.reduce(0) { $0 + edge(i, $1) } / span.count
            guard score >= threshold else { continue }
            if best == nil || score > best!.score || (score == best!.score && abs(i - center) < abs(best!.at - center)) { best = (i, score) }
        }
        return best?.at
    }
}

/// ScreenCaptureKit captures (Screen Recording permission required).
enum ScreenGrabber {
    /// Every display as it looks right now.
    @MainActor static func freeze() async throws -> [FrozenScreen] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        var shots: [FrozenScreen] = []
        for screen in NSScreen.screens {
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                  let display = content.displays.first(where: { $0.displayID == id }) else { continue }
            let config = SCStreamConfiguration()
            config.width = Int(screen.frame.width * screen.backingScaleFactor)
            config.height = Int(screen.frame.height * screen.backingScaleFactor)
            config.showsCursor = false
            config.captureResolution = .best
            let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: display, excludingWindows: []),
                                                                   configuration: config)
            shots.append(FrozenScreen(frame: screen.frame, image: image))
        }
        return shots
    }

    /// One window on its own: no overlapping windows, transparent rounded corners. Nil without permission.
    @MainActor static func window(_ id: CGWindowID, scale: CGFloat) async -> CGImage? {
        guard CGPreflightScreenCaptureAccess(),
              let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
              let window = content.windows.first(where: { $0.windowID == id }) else { return nil }
        let config = SCStreamConfiguration()
        config.width = Int(window.frame.width * scale)
        config.height = Int(window.frame.height * scale)
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.captureResolution = .best
        return try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: config)
    }
}
