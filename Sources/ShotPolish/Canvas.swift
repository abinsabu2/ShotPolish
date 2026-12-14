import AppKit
import SwiftUI

struct CanvasRepresentable: NSViewRepresentable {
    @ObservedObject var model: EditorModel

    func makeNSView(context: Context) -> CanvasView { CanvasView(model: model) }
    func updateNSView(_ view: CanvasView, context: Context) {
        view.needsDisplay = true
        view.window?.invalidateCursorRects(for: view)
    }
}

/// Shows the preview and turns mouse input into content-pixel edits.
final class CanvasView: NSView {
    let model: EditorModel
    private var cropDrag: (start: CGPoint, end: CGPoint)?
    private var lastDrag: CGPoint?

    init(model: EditorModel) {
        self.model = model
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: model.tool == .select ? .arrow : .crosshair) }

    // MARK: Geometry: view (flipped points) ↔ canvas (bottom-left pixels) ↔ content (top-left pixels)

    var imageRect: CGRect {
        let canvas = model.layout.canvas
        let area = bounds.insetBy(dx: 20, dy: 20)
        let s = max(0.01, min(area.width / canvas.width, area.height / canvas.height))
        let size = CGSize(width: canvas.width * s, height: canvas.height * s)
        return CGRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width, height: size.height)
    }

    func contentPoint(_ v: CGPoint) -> CGPoint {
        let r = imageRect, canvas = model.layout.canvas
        let c = CGPoint(x: (v.x - r.minX) / r.width * canvas.width, y: canvas.height - (v.y - r.minY) / r.height * canvas.height)
        return model.layout.content(fromCanvas: c)
    }

    func viewPoint(_ p: CGPoint) -> CGPoint {
        let r = imageRect, canvas = model.layout.canvas
        let c = model.layout.canvas(fromContent: p)
        return CGPoint(x: r.minX + c.x / canvas.width * r.width, y: r.minY + (canvas.height - c.y) / canvas.height * r.height)
    }

    private func viewRect(_ r: CGRect) -> CGRect {
        let a = viewPoint(r.origin), b = viewPoint(CGPoint(x: r.maxX, y: r.maxY))
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        NSColor.underPageBackgroundColor.setFill()
        bounds.fill()
        guard let preview = model.preview else { return }
        NSImage(cgImage: preview, size: .zero).draw(in: imageRect, from: .zero, operation: .sourceOver, fraction: 1,
                                                    respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
        let dash: [CGFloat] = [5, 4]
        if let i = model.selection, model.marks.annotations.indices.contains(i) {
            let path = NSBezierPath(rect: viewRect(model.marks.annotations[i].bounds))
            path.setLineDash(dash, count: 2, phase: 0)
            NSColor.controlAccentColor.setStroke()
            path.lineWidth = 1.5
            path.stroke()
        }
        if let drag = cropDrag {
            let path = NSBezierPath(rect: viewRect(CGRect(x: drag.start.x, y: drag.start.y, width: drag.end.x - drag.start.x, height: drag.end.y - drag.start.y)))
            path.setLineDash(dash, count: 2, phase: 0)
            NSColor.white.setStroke()
            path.lineWidth = 2
            path.stroke()
        }
    }

    // MARK: Mouse & keys

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let p = contentPoint(convert(event.locationInWindow, from: nil))
        switch model.tool {
        case .select: model.select(at: p); lastDrag = p
        case .text: if let text = Self.ask("Add text") { model.addText(text, at: p) }
        case .number: model.addNumber(at: p)
        case .picker: model.pickColor(at: p)
        case .crop: cropDrag = (p, p)
        default: model.beginDraft(at: p)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let p = contentPoint(convert(event.locationInWindow, from: nil))
        switch model.tool {
        case .select:
            if let last = lastDrag { model.moveSelection(by: CGSize(width: p.x - last.x, height: p.y - last.y)) }
            lastDrag = p
        case .crop:
            cropDrag?.end = p
            needsDisplay = true
        default: model.extendDraft(to: p)
        }
    }

    override func mouseUp(with event: NSEvent) {
        switch model.tool {
        case .select: model.endMove(); lastDrag = nil
        case .crop:
            if let drag = cropDrag {
                model.crop(to: CGRect(x: drag.start.x, y: drag.start.y, width: drag.end.x - drag.start.x, height: drag.end.y - drag.start.y))
            }
            cropDrag = nil
            needsDisplay = true
        default: model.endDraft()
        }
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 51, 117: model.deleteSelection()   // ⌫, ⌦
        case 53: model.selection = nil          // Esc
        default: super.keyDown(with: event)
        }
    }

    /// Text input for the Text tool (⌃⌘Space opens the emoji picker).
    static func ask(_ title: String) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        alert.accessoryView = field
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn, !field.stringValue.isEmpty else { return nil }
        return field.stringValue
    }
}
