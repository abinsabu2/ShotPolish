import AppKit
import Carbon.HIToolbox
import CoreImage
import CoreText
import SwiftUI

/// `ShotPolish --selftest [out.png]`: OCR, redaction, annotations, filters, export, history and editor geometry
/// on a synthetic screenshot. Needs no permissions; never touches the real history or settings.
@MainActor
enum SelfTest {
    static func run() -> Never {
        _ = NSApplication.shared
        History.folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("shotpolish-selftest-history")
        try? FileManager.default.removeItem(at: History.folder)
        Prefs.defaults = UserDefaults(suiteName: "shotpolish-selftest")!
        Prefs.defaults.removePersistentDomain(forName: "shotpolish-selftest")
        let outPath = CommandLine.arguments.last.flatMap { $0.hasSuffix(".png") ? $0 : nil } ?? NSTemporaryDirectory() + "shotpolish-selftest.png"
        let red = RGBA(r: 1, g: 0, b: 0)

        // 1. Vision scan: email text near the top, QR code bottom-right.
        let shot = makeShot()
        let scan = Redactor.scan(shot)
        check(scan.text.contains("jane.doe@example.com"), "OCR text: \(scan.text)")
        check(scan.sensitive.count == 1, "one sensitive box, got \(scan.sensitive)")
        check(scan.sensitive[0].minX > 120, "box covers only the email (minX \(scan.sensitive[0].minX))")
        check(scan.sensitive[0].midY < 100, "box flipped to top-left origin (midY \(scan.sensitive[0].midY))")
        check(scan.codes == ["https://example.com/qr"], "QR payload: \(scan.codes)")
        check(scan.faces.isEmpty, "no faces in a text screenshot")
        check(Redactor.sensitiveRanges(in: "build 2026-12-14 v1.2.3").isEmpty, "no false positive on dates/versions")
        check(!Redactor.sensitiveRanges(in: "SSN 123-45-6789").isEmpty, "SSN detected")

        // 2. An annotation lands on the matching output pixel (padding offset, y not mirrored).
        var style = Style()
        style.shadow = 0
        let box = Annotation(kind: .rect, points: [CGPoint(x: 600, y: 200), CGPoint(x: 700, y: 260)], color: red, width: 2, filled: true)
        let size = CGSize(width: shot.width, height: shot.height)
        let out = Renderer.render(shot, style: style) { Painter.draw([box], in: $0, contentSize: size, layers: .init()) }!
        let pad: CGFloat = 72   // 900 × 0.08
        check(out.width == 900 + 144 && out.height == 300 + 144, "padded size \(out.width)×\(out.height)")
        check(isColor(Filters.pixel(out, at: CGPoint(x: pad + 650, y: pad + 230)), red), "rect at its pixel position")
        check(isColor(Filters.pixel(out, at: CGPoint(x: pad + 650, y: pad + 70)), RGBA(r: 1, g: 1, b: 1)), "nothing at the mirrored position")
        style.aspect = .square
        let square = Renderer.render(shot, style: style)!
        check(square.width == square.height && square.width == 900 + 144, "square \(square.width)×\(square.height)")

        // 3. Crop and window frame.
        style = Style()
        style.padding = 0
        let crop = CGRect(x: 600, y: 200, width: 100, height: 60)
        let cropped = Renderer.render(shot, crop: crop, style: style) { Painter.draw([box], in: $0, contentSize: size, layers: .init()) }!
        check(cropped.width == 100 && cropped.height == 60, "crop size \(cropped.width)×\(cropped.height)")
        check(isColor(Filters.pixel(cropped, at: CGPoint(x: 50, y: 30)), red), "crop keeps the rect")
        style.windowFrame = true
        let framed = Renderer.render(shot, crop: crop, style: style)!
        check(framed.height == 80, "title bar adds 20 px, got \(framed.height)")
        check(isColor(Filters.pixel(framed, at: CGPoint(x: 90, y: 5)), RGBA(r: 0.93, g: 0.93, b: 0.93)), "title bar color")

        // 4. Censor modes, spotlight, the other marks.
        let censorRect = scan.sensitive[0]
        let solid = Annotation(kind: .censor, points: [censorRect.origin, CGPoint(x: censorRect.maxX, y: censorRect.maxY)], color: red, width: 2)
        let layers = Painter.Layers(pixelated: Filters.pixelated(shot), blurred: Filters.blurred(shot))
        check(layers.pixelated?.width == shot.width && layers.blurred?.width == shot.width, "pixelate/blur layers")
        let spot = Annotation(kind: .spotlight, points: [CGPoint(x: 0, y: 150), CGPoint(x: 200, y: 299)], color: red, width: 2)
        let others = [Annotation.Kind.arrow, .line, .ellipse, .pencil, .marker, .measure].enumerated().map { i, kind in
            Annotation(kind: kind, points: [CGPoint(x: 250 + i * 60, y: 140), CGPoint(x: 290 + i * 60, y: 190)], color: RGBA.palette[i], width: 4)
        } + [Annotation(kind: .text, points: [CGPoint(x: 30, y: 100)], color: red, width: 6, text: "Hello 👋"),
             Annotation(kind: .number, points: [CGPoint(x: 230, y: 250)], color: RGBA.palette[4], width: 6, text: "1")]
        style = Style()
        style.shadow = 0
        let marked = Renderer.render(shot, style: style) { Painter.draw([solid, spot] + others, in: $0, contentSize: size, layers: layers) }!
        let inside = CGPoint(x: pad + censorRect.midX, y: pad + censorRect.midY)
        check(isColor(Filters.pixel(marked, at: inside), RGBA(r: 0.12, g: 0.12, b: 0.12)), "solid censor covers the email")
        check(isColor(Filters.pixel(marked, at: CGPoint(x: pad + 100, y: pad + 200)), RGBA(r: 1, g: 1, b: 1)), "spotlight keeps its area bright")
        check((Filters.pixel(marked, at: CGPoint(x: pad + 850, y: pad + 20))?.r ?? 1) < 0.5, "spotlight dims the rest")
        write(marked, to: outPath)

        // 5. Filters: invert, flip, effects, background removal.
        check(isColor(Filters.pixel(Filters.apply(Adjust(invert: true), to: shot, cutout: nil), at: CGPoint(x: 850, y: 20)), RGBA(r: 0, g: 0, b: 0)), "invert")
        let half = halfRed()
        let flipped = Filters.apply(Adjust(flipH: true), to: half, cutout: nil)
        check(isColor(Filters.pixel(flipped, at: CGPoint(x: 10, y: 25)), RGBA(r: 1, g: 1, b: 1))
              && isColor(Filters.pixel(flipped, at: CGPoint(x: 90, y: 25)), red), "flip horizontal")
        let vflip = Filters.apply(Adjust(flipV: true), to: shot, cutout: nil)
        check(isColor(Filters.pixel(vflip, at: CGPoint(x: 650, y: 230)), RGBA(r: 1, g: 1, b: 1)), "flip vertical keeps size/white area")
        for effect in Effect.allCases where effect != .none {
            check(Filters.apply(Adjust(effect: effect), to: shot, cutout: nil).width == shot.width, "effect \(effect.rawValue)")
        }
        let mono = Filters.apply(Adjust(saturation: 0), to: half, cutout: nil)
        let grey = Filters.pixel(mono, at: CGPoint(x: 10, y: 25))!
        check(abs(grey.r - grey.g) < 0.05 && abs(grey.g - grey.b) < 0.05, "saturation 0 is grey")
        if let owl = AppDelegate.load(URL(fileURLWithPath: "/Library/User Pictures/Animals/Owl.heic")) {
            let cut = Filters.removeBackground(owl)
            check(cut != nil && Filters.pixel(cut!, at: CGPoint(x: 2, y: 2))?.a == 0, "background removal makes the corner transparent")
        }

        // 6. Export formats (JPEG flattens transparency onto white).
        for format in ExportFormat.allCases {
            let data = Exporter.data(out, format: format, quality: 0.8)
            let back = data.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
            check(back?.width == out.width && back?.height == out.height, "\(format.rawValue) round trip")
        }
        var none = Style()
        none.background = Background.all.count - 1   // transparent
        let clear = Renderer.render(shot, style: none)!
        let jpeg = Exporter.data(clear, format: .jpeg, quality: 0.9).flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }!
        check((Filters.pixel(jpeg, at: CGPoint(x: 2, y: 2))?.r ?? 0) > 0.9, "JPEG transparent area is white")

        // 7. History keeps editable marks.
        let temp = URL(fileURLWithPath: NSTemporaryDirectory() + "shotpolish-selftest-capture.png")
        write(shot, to: temp.path)
        let saved = History.add(fileAt: temp)
        check(saved != nil && !FileManager.default.fileExists(atPath: temp.path), "history add moves the capture")
        check(History.recent(10).map(\.lastPathComponent) == [saved!.lastPathComponent], "history lists it: \(History.recent(10))")
        let edits = Edits(annotations: [box, solid], crop: crop, style: style, adjust: Adjust(invert: true))
        History.saveEdits(edits, for: saved!)
        check(History.loadEdits(for: saved!) == edits, "history edits round trip")

        // 8. Every tool icon exists.
        for tool in Tool.allCases { check(NSImage(systemSymbolName: tool.symbol, accessibilityDescription: nil) != nil, "SF Symbol \(tool.symbol)") }

        // 8b. Global hot keys register, and a press only runs its own action (Carbon dispatch by id).
        var hits = [0, 0, 0, 0]
        let hotKeys = [kVK_ANSI_S, kVK_ANSI_F, kVK_ANSI_T, kVK_ANSI_Q].enumerated().map { i, key in
            GlobalHotKey(keyCode: UInt32(key)) { hits[i] += 1 }
        }
        check(hotKeys.allSatisfy { $0.status == noErr }, "⌃⌥S/F/T/Q register (quit ShotPolish first): \(hotKeys.map(\.status))")
        var event: EventRef?
        CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), 0, 0, &event)
        var pressed = EventHotKeyID(signature: OSType(0x53_48_50_4C), id: hotKeys[2].id)
        SetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), MemoryLayout<EventHotKeyID>.size, &pressed)
        SendEventToEventTarget(event, GetApplicationEventTarget())
        ReleaseEvent(event)
        check(hits == [0, 0, 1, 0], "only the pressed hot key fires: \(hits)")

        // 9. Editor: a drawn rect shows up where the canvas maps it; undo/redo; history sidecar restores it.
        let model = EditorModel(shot: shot, historyURL: saved)
        check(model.marks == Marks(annotations: [box, solid], crop: crop), "editor restores history edits")
        let editor = EditorModel(shot: shot)
        editor.style = { var s = Style(); s.windowFrame = true; return s }()
        editor.tool = .rect
        editor.filled = true
        editor.color = red
        editor.beginDraft(at: CGPoint(x: 600, y: 200))
        editor.extendDraft(to: CGPoint(x: 700, y: 260))
        editor.endDraft()
        check(editor.marks.annotations.count == 1, "draft committed")
        let canvas = CanvasView(model: editor)
        canvas.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        let v = canvas.viewPoint(CGPoint(x: 650, y: 230))
        let back = canvas.contentPoint(v)
        check(abs(back.x - 650) < 0.01 && abs(back.y - 230) < 0.01, "view ↔ content round trip")
        let r = canvas.imageRect, preview = editor.preview!
        let px = CGPoint(x: (v.x - r.minX) / r.width * CGFloat(preview.width), y: (v.y - r.minY) / r.height * CGFloat(preview.height))
        check(isColor(Filters.pixel(preview, at: px), red), "canvas point lands on the drawn rect in the preview")
        editor.undo()
        check(editor.marks.annotations.isEmpty && editor.canRedo, "undo")
        editor.redo()
        check(editor.marks.annotations.count == 1, "redo")
        editor.select(at: CGPoint(x: 650, y: 230))
        check(editor.selection == 0, "select by click")
        editor.moveSelection(by: CGSize(width: 10, height: 0))
        editor.endMove()
        check(editor.marks.annotations[0].start.x == 610, "move selection")
        editor.deleteSelection()
        check(editor.marks.annotations.isEmpty, "delete selection")
        editor.undo()
        editor.crop(to: CGRect(x: 550, y: 150, width: 200, height: 140))
        check(editor.layout.visible == CGRect(x: 550, y: 150, width: 200, height: 140), "crop")
        editor.resetCrop()
        let clipboard = NSPasteboard.general.pasteboardItems?.map { item in
            item.types.reduce(into: [NSPasteboard.PasteboardType: Data]()) { $0[$1] = item.data(forType: $1) }
        } ?? []
        editor.pickColor(at: CGPoint(x: 850, y: 20))
        let copiedHex = NSPasteboard.general.string(forType: .string)
        NSPasteboard.general.clearContents()   // give the user's clipboard back
        NSPasteboard.general.writeObjects(clipboard.map { types in
            let item = NSPasteboardItem()
            types.forEach { item.setData($1, forType: $0) }
            return item
        })
        check(editor.color.hex == "#FFFFFF" && copiedHex == "#FFFFFF", "color sampler \(editor.color.hex)")

        // 10. Editor window, drawn offscreen after the Vision scan finishes.
        let view = NSHostingView(rootView: EditorView(model: editor))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 760), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        let deadline = Date().addingTimeInterval(10)
        while editor.scan == nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        editor.redactSensitive()
        check(editor.marks.annotations.count == 2, "redact adds a censor mark")
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        view.layoutSubtreeIfNeeded()
        // CALayer render: SwiftUI text sits in its own layers, which cacheDisplay skips.
        view.wantsLayer = true
        view.layer!.displayIfNeeded()
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width) * 2, pixelsHigh: Int(view.bounds.height) * 2,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let snap = NSGraphicsContext(bitmapImageRep: rep)!.cgContext
        snap.translateBy(x: 0, y: CGFloat(rep.pixelsHigh))
        snap.scaleBy(x: 2, y: -2)   // layers draw top-down
        snap.setFillColor(NSColor.windowBackgroundColor.cgColor)
        snap.fill(view.bounds)
        view.layer!.render(in: snap)
        let editorPath = outPath.replacingOccurrences(of: ".png", with: "-editor.png")
        check((try? rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: editorPath))) != nil, "write \(editorPath)")

        // 11. Capture overlay: geometry across an awkwardly placed second display (no Screen Recording needed).
        let primaryHeight: CGFloat = 982
        let blue = RGBA(r: 0, g: 0, b: 1), green = RGBA(r: 0, g: 1, b: 0), black = RGBA(r: 0, g: 0, b: 0)
        let primary = FrozenScreen(frame: CGRect(x: 0, y: 0, width: 1512, height: 982),   // 2×: left 100 pt green, black from x 500 pt
                                   image: screenImage(3024, 1964, [(CGRect(x: 0, y: 0, width: 200, height: 1964), green),
                                                                   (CGRect(x: 1000, y: 0, width: 2024, height: 1964), black)]))
        let secondary = FrozenScreen(frame: CGRect(x: -1920, y: 200, width: 1920, height: 1080),   // 2×: right 100 pt blue, window block red
                                     image: screenImage(3840, 2160, [(CGRect(x: 3640, y: 0, width: 200, height: 2160), blue),
                                                                     (CGRect(x: 400, y: 200, width: 800, height: 600), red)]))
        let screens = [primary, secondary]
        let cgWindow = CGRect(x: -1720, y: -198, width: 400, height: 300)
        check(Geometry.appKit(fromCG: cgWindow, primaryHeight: primaryHeight) == CGRect(x: -1720, y: 880, width: 400, height: 300), "CG → AppKit window frame")
        let windowList = [SnapWindow(id: 7, frame: Geometry.appKit(fromCG: cgWindow, primaryHeight: primaryHeight))]
        let hit = Geometry.window(at: CGPoint(x: -1500, y: 1000), in: windowList)
        check(hit?.id == 7 && Geometry.window(at: CGPoint(x: 100, y: 100), in: windowList) == nil, "window hit-test")
        check(Geometry.pixelRect(hit!.frame, on: secondary) == CGRect(x: 400, y: 200, width: 800, height: 600), "window pixel rect")
        let windowCrop = Geometry.crop(hit!.frame, from: screens)!
        check(windowCrop.width == 800 && windowCrop.height == 600 && isColor(Filters.pixel(windowCrop, at: CGPoint(x: 1, y: 1)), red)
              && isColor(Filters.pixel(windowCrop, at: CGPoint(x: 798, y: 598)), red), "window crop is exactly the red block")
        let small = Geometry.crop(CGRect(x: 300, y: 300, width: 100, height: 50), from: screens)!
        check(small.width == 200 && small.height == 100, "100×50 pt → 200×100 px, got \(small.width)×\(small.height)")
        let stitched = Geometry.crop(CGRect(x: -50, y: 400, width: 100, height: 100), from: screens)!
        check(stitched.width == 200 && stitched.height == 200 && isColor(Filters.pixel(stitched, at: CGPoint(x: 50, y: 100)), blue)
              && isColor(Filters.pixel(stitched, at: CGPoint(x: 150, y: 100)), green), "selection stitched across displays")
        let edges = EdgeMap(primary)!
        check(edges.snapX(496, near: 500) == 500 && edges.snapX(480, near: 500) == 480 && edges.snapY(500, near: 300) == 500, "edge snap")
        check(Geometry.rect(from: .zero, to: CGPoint(x: 160, y: 10), ratio: 16.0 / 9) == CGRect(x: 0, y: 0, width: 160, height: 90), "16:9 lock")
        check(Geometry.rect(from: CGPoint(x: 100, y: 100), to: CGPoint(x: 50, y: 60), ratio: nil) == CGRect(x: 50, y: 60, width: 50, height: 40), "drag up-left")
        let r0 = CGRect(x: 100, y: 100, width: 50, height: 40)
        check(Geometry.handle(at: CGPoint(x: 101, y: 139), of: r0, tolerance: 6) == .topLeft && Geometry.handle(at: CGPoint(x: 125, y: 120), of: r0, tolerance: 6) == .move
              && Geometry.handle(at: CGPoint(x: 300, y: 300), of: r0, tolerance: 6) == .none, "handles")
        check(Geometry.resize(r0, .bottomRight, to: CGPoint(x: 200, y: 50), ratio: nil) == CGRect(x: 100, y: 50, width: 100, height: 90), "resize")

        var delivered: (image: CGImage, mode: CaptureMode)?
        let overlay = OverlayController(screens: screens, windowList: windowList, mode: .edit) { delivered = ($0, $1) }
        overlay.mouseDown(at: CGPoint(x: 200, y: 300), flags: .option, clicks: 1)
        overlay.mouseDragged(to: CGPoint(x: 300, y: 350), flags: .option)
        overlay.mouseUp(at: CGPoint(x: 300, y: 350))
        check(overlay.selection == CGRect(x: 200, y: 300, width: 100, height: 50) && delivered == nil, "edit mode keeps the selection to adjust")
        overlay.setRatio(1)
        check(overlay.selection == CGRect(x: 200, y: 250, width: 100, height: 100) && overlay.pixelSize == CGSize(width: 200, height: 200), "1:1 preset")
        overlay.setPixelSize(CGSize(width: 1280, height: 720))
        check(overlay.pixelSize == CGSize(width: 1280, height: 720), "720p preset")
        overlay.mouseDown(at: CGPoint(x: 400, y: 600), flags: [], clicks: 1)
        overlay.mouseDragged(to: CGPoint(x: 496, y: 650), flags: [])
        check(overlay.selection == CGRect(x: 400, y: 600, width: 100, height: 50), "drag snaps to the edge at x 500: \(String(describing: overlay.selection))")
        overlay.mouseUp(at: CGPoint(x: 496, y: 650))
        let overlayView = OverlayView(screen: primary, controller: overlay)   // snapshot before confirming
        overlayView.frame = CGRect(origin: .zero, size: primary.frame.size)
        overlay.selection = CGRect(x: 300, y: 250, width: 640, height: 360)
        overlayView.refresh()
        let overlayPath = outPath.replacingOccurrences(of: ".png", with: "-overlay.png")
        snapshot(overlayView, to: overlayPath)
        overlay.confirm()
        check(delivered?.image.width == 1280 && delivered?.mode == .edit && OverlayController.current == nil, "confirm delivers the crop")

        delivered = nil
        let quick = OverlayController(screens: screens, windowList: windowList, mode: .text) { delivered = ($0, $1) }
        quick.mouseMoved(to: CGPoint(x: -1500, y: 1000))
        check(quick.hovered?.id == 7, "hover highlights the window")
        let aimView = OverlayView(screen: secondary, controller: quick)
        aimView.frame = CGRect(origin: .zero, size: secondary.frame.size)
        snapshot(aimView, to: outPath.replacingOccurrences(of: ".png", with: "-aim.png"), scale: 0.5)
        quick.mouseDown(at: CGPoint(x: -1500, y: 1000), flags: [], clicks: 1)
        quick.mouseUp(at: CGPoint(x: -1500, y: 1000))   // click = that window; no permission here, so the frozen crop
        let wait = Date().addingTimeInterval(5)
        while delivered == nil && Date() < wait { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        check(delivered?.image.width == 800 && delivered?.mode == .text, "window click captures the window")
        let esc = GlobalHotKey(keyCode: UInt32(kVK_Escape), modifiers: 0) {}
        check(esc.status == noErr, "Esc hot key registers: \(esc.status)")
        for symbol in ["text.viewfinder", "square.and.arrow.down", "pin", "doc.on.doc", "xmark"] {
            check(NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil, "SF Symbol \(symbol)")
        }

        // 12. Scroll capture: frames of a page under a sticky header (40 rows) and footer (30 rows); the right 20 px
        // change every frame like an overlay scrollbar.
        func pageColor(_ y: Int) -> RGBA { RGBA(r: CGFloat(y % 256) / 255, g: CGFloat(y / 256 * 40) / 255, b: CGFloat(y * 7 % 256) / 255) }
        let headerColor = RGBA(r: 0.2, g: 0.6, b: 0.9), footerColor = RGBA(r: 0.9, g: 0.5, b: 0.1)
        func scrollFrame(_ offset: Int, _ n: Int) -> CGImage {
            var blocks: [(CGRect, RGBA)] = [(CGRect(x: 0, y: 0, width: 100, height: 40), headerColor),
                                            (CGRect(x: 0, y: 370, width: 100, height: 30), footerColor),
                                            (CGRect(x: 180, y: 0, width: 20, height: 400), RGBA(r: CGFloat(n) / 10, g: 0, b: 0))]
            for row in 0..<330 { blocks.append((CGRect(x: 0, y: 40 + row, width: 100, height: 1), pageColor(offset + row))) }
            return screenImage(200, 400, blocks)
        }
        var stitch = ScrollStitcher(first: scrollFrame(0, 0), ignoreRight: 24)!
        let steps = [(100, 1), (100, 2), (250, 3), (900, 4), (400, 5), (550, 6)].map { stitch.add(scrollFrame($0.0, $0.1)) }
        check(steps == [.added(100), .same, .added(150), .lost, .added(150), .added(150)], "scroll steps: \(steps)")
        let long = stitch.image()!
        check(long.height == 950 && stitch.height == 950, "stitched height: \(long.height)")
        check(Filters.pixel(long, at: CGPoint(x: 10, y: 5))?.hex == headerColor.hex && Filters.pixel(long, at: CGPoint(x: 10, y: 945))?.hex == footerColor.hex,
              "header once on top, footer at the end")
        for row in [0, 99, 329, 330, 600, 879] {
            check(Filters.pixel(long, at: CGPoint(x: 10, y: 40 + row))?.hex == pageColor(row).hex, "stitched page row \(row)")
        }
        check(Geometry.displayLocal(CGRect(x: -1720, y: 880, width: 400, height: 300), in: secondary.frame) == CGRect(x: 200, y: 100, width: 400, height: 300),
              "scroll area in display coordinates")
        check(NSImage(systemSymbolName: "scroll", accessibilityDescription: nil) != nil, "SF Symbol scroll")

        // 13. Save to the chosen folder: two saves in the same second both survive.
        let saveFolder = FileManager.default.temporaryDirectory.appendingPathComponent("ShotPolish-selftest-save-\(getpid())")
        try? FileManager.default.createDirectory(at: saveFolder, withIntermediateDirectories: true)
        Prefs.saveFolder = saveFolder
        let saver = EditorModel(shot: shot)
        saver.saveToFolder()
        saver.saveToFolder()
        let saves = (try? FileManager.default.contentsOfDirectory(atPath: saveFolder.path)) ?? []
        check(saves.count == 2 && saver.status == "Saved to \(saveFolder.lastPathComponent)", "save to folder: \(saves), \(saver.status)")
        try? FileManager.default.removeItem(at: saveFolder)

        // 14. Copied text history (selftest settings suite, clipboard untouched).
        ["one", "  two\n", "one", "", "three\nline 2"].forEach(TextHistory.add)
        check(TextHistory.recent == ["three\nline 2", "one", "two"], "text history order: \(TextHistory.recent)")
        (0..<25).forEach { TextHistory.add("text \($0)") }
        check(TextHistory.recent.count == TextHistory.keep && TextHistory.recent.first == "text 24", "text history keeps \(TextHistory.keep)")
        TextHistory.clear()
        check(TextHistory.recent.isEmpty, "text history clear")

        try? FileManager.default.removeItem(at: History.folder)
        Prefs.defaults.removePersistentDomain(forName: "shotpolish-selftest")
        print("selftest OK -> \(outPath), \(editorPath), \(overlayPath)")
        exit(0)
    }

    private static func makeShot() -> CGImage {
        let w = 900, h = 300
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let font = CTFontCreateWithName("Helvetica" as CFString, 36, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "Contact: jane.doe@example.com", attributes: [.font: font]))
        ctx.textPosition = CGPoint(x: 30, y: 230)   // near the top (CG origin is bottom-left)
        CTLineDraw(line, ctx)
        let qr = CIFilter(name: "CIQRCodeGenerator", parameters: ["inputMessage": Data("https://example.com/qr".utf8)])!.outputImage!
            .transformed(by: CGAffineTransform(scaleX: 4, y: 4))
        let qrImage = CIContext().createCGImage(qr, from: qr.extent)!
        ctx.draw(qrImage, in: CGRect(x: 780, y: 10, width: qrImage.width, height: qrImage.height))   // bottom-right
        return ctx.makeImage()!
    }

    /// White screen with colored blocks (pixel rects, top-left origin).
    private static func screenImage(_ w: Int, _ h: Int, _ blocks: [(CGRect, RGBA)]) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        for (r, color) in blocks {
            ctx.setFillColor(color.cg)
            ctx.fill(CGRect(x: r.minX, y: CGFloat(h) - r.maxY, width: r.width, height: r.height))
        }
        return ctx.makeImage()!
    }

    /// Layer render (SwiftUI text sits in its own layers, which cacheDisplay skips).
    private static func snapshot(_ view: NSView, to path: String, scale: CGFloat = 1) {
        let window = NSWindow(contentRect: view.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = view
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        view.layoutSubtreeIfNeeded()
        view.wantsLayer = true
        view.displayIfNeeded()
        view.layer!.displayIfNeeded()
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * scale), pixelsHigh: Int(view.bounds.height * scale),
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let ctx = NSGraphicsContext(bitmapImageRep: rep)!.cgContext
        ctx.scaleBy(x: scale, y: scale)
        view.layer!.render(in: ctx)
        check((try? rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))) != nil, "write \(path)")
    }

    /// 100 × 50, left half red.
    private static func halfRed() -> CGImage {
        let ctx = CGContext(data: nil, width: 100, height: 50, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 100, height: 50))
        ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 50, height: 50))
        return ctx.makeImage()!
    }

    private static func isColor(_ c: RGBA?, _ expected: RGBA) -> Bool {
        guard let c else { return false }
        return abs(c.r - expected.r) < 0.06 && abs(c.g - expected.g) < 0.06 && abs(c.b - expected.b) < 0.06
    }

    private static func write(_ image: CGImage, to path: String) {
        check(Exporter.data(image, format: .png, quality: 1).flatMap { try? $0.write(to: URL(fileURLWithPath: path)) } != nil, "write \(path)")
    }

    private static func check(_ ok: Bool, _ what: String) {
        guard !ok else { return }
        print("selftest FAILED: \(what)")
        exit(1)
    }
}
