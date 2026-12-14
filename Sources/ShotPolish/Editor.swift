import AppKit
import SwiftUI

// No @State/@Observable: the Command Line Tools lack the SwiftUI macro plugins.

/// Undoable part of an edit.
struct Marks: Equatable {
    var annotations: [Annotation] = []
    var crop: CGRect?
}

@MainActor
final class EditorModel: ObservableObject {
    let shot: CGImage
    let historyURL: URL?
    let unit: CGFloat   // 1 stroke step in content pixels, scales with screenshot size

    @Published var style: Style { didSet { Prefs.style = style; refresh() } }
    @Published var adjust: Adjust { didSet { if adjust != oldValue { reprocess() } } }
    @Published private(set) var marks: Marks
    @Published var tool = Tool.arrow { didSet { selection = nil } }
    @Published var color = RGBA.palette[0] { didSet { restyleSelection() } }
    @Published var lineWidth: CGFloat = 3 { didSet { restyleSelection() } }
    @Published var filled = false { didSet { restyleSelection() } }
    @Published var censorMode = CensorMode.solid { didSet { restyleSelection() } }
    @Published var selection: Int?
    @Published var format = Prefs.format { didSet { Prefs.format = format } }
    @Published var quality = Prefs.quality { didSet { Prefs.quality = quality } }
    @Published var exportAt1x = Prefs.exportAt1x { didSet { Prefs.exportAt1x = exportAt1x } }
    @Published private(set) var preview: CGImage?
    @Published private(set) var scan: Redactor.Scan?
    @Published private(set) var status = ""

    private var content: CGImage            // shot after `adjust`
    private var cutout: CGImage?            // background removed (computed on demand)
    private var cutoutRunning = false
    private var layers = Painter.Layers()   // pixelated/blurred content for censor marks
    private var draft: Annotation?
    private var undoStack: [Marks] = [], redoStack: [Marks] = []
    private var moved = false

    init(shot: CGImage, historyURL: URL? = nil) {
        self.shot = shot
        self.historyURL = historyURL
        unit = max(1, CGFloat(max(shot.width, shot.height)) / 1000)
        let edits = historyURL.flatMap(History.loadEdits)
        style = edits?.style ?? Prefs.style
        adjust = edits?.adjust ?? Adjust()
        marks = Marks(annotations: edits?.annotations ?? [], crop: edits?.crop)
        content = shot
        reprocess()
        Task { [weak self, shot] in
            let result = await Task.detached { Redactor.scan(shot) }.value
            self?.scan = result
        }
    }

    var layout: Layout { Layout(contentSize: CGSize(width: content.width, height: content.height), crop: marks.crop, style: style) }
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    var outputSize: CGSize { let c = layout.canvas, s: CGFloat = exportAt1x ? 0.5 : 1; return CGSize(width: c.width * s, height: c.height * s) }

    // MARK: Rendering

    func render(scale: CGFloat) -> CGImage? {
        let list = marks.annotations + (draft.map { [$0] } ?? [])
        if layers.pixelated == nil, list.contains(where: { $0.kind == .censor && $0.censor == .pixelate }) { layers.pixelated = Filters.pixelated(content) }
        if layers.blurred == nil, list.contains(where: { $0.kind == .censor && $0.censor == .blur }) { layers.blurred = Filters.blurred(content) }
        let size = CGSize(width: content.width, height: content.height), layers = layers
        return Renderer.render(content, crop: marks.crop, style: style, scale: scale) { ctx in
            Painter.draw(list, in: ctx, contentSize: size, layers: layers)
        }
    }

    private func refresh() {
        // Preview at ≤ 1600 px keeps drags smooth; export renders at full size.
        let canvas = layout.canvas
        preview = render(scale: min(1, 1600 / max(canvas.width, canvas.height)))
        status = ""
    }

    private func reprocess() {
        if adjust.removeBackground && cutout == nil && !cutoutRunning {
            cutoutRunning = true
            status = "Removing background…"
            Task { [weak self, shot] in
                let result = await Task.detached { Filters.removeBackground(shot) }.value
                guard let self else { return }
                cutoutRunning = false
                cutout = result
                if result == nil { adjust.removeBackground = false; status = "No subject found" } else { reprocess() }
            }
        }
        content = Filters.apply(adjust, to: shot, cutout: cutout)
        layers = Painter.Layers()
        refresh()
    }

    // MARK: Annotation edits (all undoable)

    private func commit(_ change: (inout Marks) -> Void) {
        undoStack.append(marks)
        redoStack.removeAll()
        change(&marks)
        refresh()
    }

    func undo() {
        guard let last = undoStack.popLast() else { return }
        redoStack.append(marks)
        marks = last
        selection = nil
        refresh()
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(marks)
        marks = next
        selection = nil
        refresh()
    }

    private func newAnnotation(_ kind: Annotation.Kind, at p: CGPoint, text: String = "") -> Annotation {
        Annotation(kind: kind, points: [p, p], color: color, width: lineWidth * unit, filled: filled, text: text, censor: censorMode)
    }

    func beginDraft(at p: CGPoint) {
        guard let kind = tool.kind else { return }
        draft = newAnnotation(kind, at: p)
    }

    func extendDraft(to p: CGPoint) {
        guard var d = draft else { return }
        if d.kind == .pencil || d.kind == .marker { d.points.append(p) } else { d.points[1] = p }
        draft = d
        refresh()
    }

    func endDraft() {
        guard let d = draft else { return }
        draft = nil
        if max(d.rect.width, d.rect.height) >= 3 || d.points.count > 2 { commit { $0.annotations.append(d) } } else { refresh() }
    }

    func addText(_ text: String, at p: CGPoint) { commit { $0.annotations.append(newAnnotation(.text, at: p, text: text)) } }

    func addNumber(at p: CGPoint) {
        let n = marks.annotations.filter { $0.kind == .number }.count + 1
        commit { $0.annotations.append(newAnnotation(.number, at: p, text: "\(n)")) }
    }

    func select(at p: CGPoint) {
        selection = Painter.hit(marks.annotations, at: p)
        moved = false
        guard let i = selection else { return }
        let a = marks.annotations[i]
        color = a.color
        filled = a.filled
        censorMode = a.censor
        lineWidth = a.width / unit
    }

    func moveSelection(by d: CGSize) {
        guard let i = selection else { return }
        if !moved { undoStack.append(marks); redoStack.removeAll(); moved = true }
        marks.annotations[i] = marks.annotations[i].moved(by: d)
        refresh()
    }

    func endMove() { moved = false }

    func deleteSelection() {
        guard let i = selection else { return }
        selection = nil
        commit { $0.annotations.remove(at: i) }
    }

    /// Style controls edit the selected mark (not undoable: slider drags would flood the stack).
    private func restyleSelection() {
        guard let i = selection, marks.annotations.indices.contains(i) else { return }
        var a = marks.annotations[i]
        (a.color, a.width, a.filled, a.censor) = (color, lineWidth * unit, filled, censorMode)
        guard a != marks.annotations[i] else { return }
        marks.annotations[i] = a
        refresh()
    }

    func crop(to r: CGRect) {
        let r = r.standardized.integral.intersection(layout.visible)
        guard r.width >= 8, r.height >= 8 else { return }
        commit { $0.crop = r }
    }

    func resetCrop() { commit { $0.crop = nil } }

    func pickColor(at p: CGPoint) {
        guard let c = Filters.pixel(content, at: p) else { return }
        color = RGBA(r: c.r, g: c.g, b: c.b)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(color.hex, forType: .string)
        status = "Copied \(color.hex)"
    }

    /// Covers OCR'd emails, phones, cards, keys and detected faces with censor marks.
    func redactSensitive() {
        guard let scan else { return }
        let w = CGFloat(shot.width), h = CGFloat(shot.height)
        let rects = (scan.sensitive + scan.faces).map { r -> CGRect in   // scan ran on the unflipped shot
            CGRect(x: adjust.flipH ? w - r.maxX : r.minX, y: adjust.flipV ? h - r.maxY : r.minY, width: r.width, height: r.height)
                .insetBy(dx: -2 * unit, dy: -2 * unit)
        }
        guard !rects.isEmpty else { status = "Nothing sensitive found"; return }
        commit { marks in
            marks.annotations += rects.map {
                Annotation(kind: .censor, points: [$0.origin, CGPoint(x: $0.maxX, y: $0.maxY)], color: color, width: unit, censor: censorMode)
            }
        }
        status = "Redacted \(rects.count) item(s)"
    }

    // MARK: Output

    private func exportImage() -> CGImage? { render(scale: exportAt1x ? 0.5 : 1) }

    func copyImage() {
        guard let image = exportImage() else { return }
        Exporter.copy(image)
        persist()
        status = "Copied"
    }

    func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        TextHistory.add(text)
        status = "Copied"
    }

    /// Straight into the save folder (menu bar › Save Folder), no dialog.
    func saveToFolder() {
        guard let image = exportImage() else { return }
        let url = Exporter.file(in: Prefs.saveFolder, format)
        persist()
        status = Exporter.write(image, to: url, format: format) ? "Saved to \(url.deletingLastPathComponent().lastPathComponent)" : "Save failed"
    }

    func save() {
        guard let image = exportImage() else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [format.type]
        panel.directoryURL = Prefs.saveFolder
        panel.nameFieldStringValue = Exporter.fileName(format)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Prefs.saveFolder = url.deletingLastPathComponent()
        persist()
        status = Exporter.write(image, to: url, format: format) ? "Saved" : "Save failed"
    }

    func pin() {
        guard let image = exportImage() else { return }
        Pin.show(image)
    }

    /// Keeps marks editable when the capture is reopened from History.
    func persist() {
        guard let historyURL else { return }
        History.saveEdits(Edits(annotations: marks.annotations, crop: marks.crop, style: style, adjust: adjust), for: historyURL)
    }
}

struct EditorView: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                toolbar.padding(.horizontal, 10).padding(.vertical, 6)
                Divider()
                CanvasRepresentable(model: model)
            }
            Divider()
            ScrollView { sidebar.padding(16) }.frame(width: 290)
        }
        .frame(minWidth: 1000, minHeight: 640)
    }

    private var toolbar: some View {
        HStack(spacing: 2) {
            ForEach(Tool.allCases, id: \.self) { tool in
                Button { model.tool = tool } label: {
                    Image(systemName: tool.symbol).frame(width: 28, height: 24)
                        .background(model.tool == tool ? Color.accentColor.opacity(0.25) : .clear, in: RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)
                .help("\(tool.label) (\(String(tool.key).uppercased()))")
                .keyboardShortcut(KeyEquivalent(tool.key), modifiers: [])
            }
            Divider().frame(height: 18).padding(.horizontal, 4)
            Button { model.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .buttonStyle(.plain).keyboardShortcut("z").disabled(!model.canUndo).help("Undo (⌘Z)")
            Button { model.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                .buttonStyle(.plain).keyboardShortcut("z", modifiers: [.command, .shift]).disabled(!model.canRedo).help("Redo (⇧⌘Z)")
            if model.marks.crop != nil { Button("Reset Crop") { model.resetCrop() }.padding(.leading, 6) }
            Spacer()
            Text(verbatim: "\(Int(model.outputSize.width)) × \(Int(model.outputSize.height)) px").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Annotate").font(.headline)
            HStack(spacing: 6) {
                ForEach(RGBA.palette.indices, id: \.self) { i in
                    Circle().fill(Color(cgColor: RGBA.palette[i].cg)).frame(width: 20, height: 20)
                        .overlay(Circle().stroke(model.color == RGBA.palette[i] ? Color.accentColor : .gray.opacity(0.4), lineWidth: model.color == RGBA.palette[i] ? 2.5 : 1))
                        .onTapGesture { model.color = RGBA.palette[i] }
                }
                ColorPicker("", selection: Binding(get: { model.color.cg }, set: { model.color = RGBA($0) })).labelsHidden()
            }
            slider("Stroke", value: $model.lineWidth, range: 1...12)
            Toggle("Fill shapes / text background", isOn: $model.filled)
            Picker("Censor", selection: $model.censorMode) {
                ForEach(CensorMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)

            Divider()
            Text("Beautify").font(.headline)
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(38), spacing: 7), count: 6), spacing: 7) {
                ForEach(Background.all.indices, id: \.self) { swatch($0) }
            }
            slider("Padding", value: $model.style.padding, range: 0...0.25)
            slider("Corners", value: $model.style.cornerRadius, range: 0...0.08)
            slider("Shadow", value: $model.style.shadow, range: 0...1)
            Picker("Aspect", selection: $model.style.aspect) {
                ForEach(Aspect.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Toggle("Window frame", isOn: $model.style.windowFrame)

            Divider()
            Text("Adjust").font(.headline)
            Picker("Effect", selection: $model.adjust.effect) {
                ForEach(Effect.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            slider("Brightness", value: $model.adjust.brightness, range: -0.5...0.5)
            slider("Contrast", value: $model.adjust.contrast, range: 0.5...1.5)
            slider("Saturation", value: $model.adjust.saturation, range: 0...2)
            slider("Sharpness", value: $model.adjust.sharpness, range: 0...2)
            HStack {
                Toggle("Flip ↔", isOn: $model.adjust.flipH)
                Toggle("Flip ↕", isOn: $model.adjust.flipV)
                Toggle("Invert", isOn: $model.adjust.invert)
            }.toggleStyle(.button)
            Toggle("Remove background", isOn: $model.adjust.removeBackground)

            Divider()
            Text("Smart").font(.headline)
            if let scan = model.scan {
                Button("Redact \(scan.sensitive.count + scan.faces.count) sensitive item(s)") { model.redactSensitive() }
                    .disabled(scan.sensitive.isEmpty && scan.faces.isEmpty)
                Button("Copy Text (\(scan.text.split(separator: "\n").count) lines)") { model.copyText(scan.text) }
                    .disabled(scan.text.isEmpty)
                ForEach(scan.codes, id: \.self) { code in
                    HStack {
                        Image(systemName: "qrcode")
                        Text(code).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Copy") { model.copyText(code) }
                        if let url = URL(string: code), ["http", "https"].contains(url.scheme?.lowercased()) {
                            Button("Open") { NSWorkspace.shared.open(url) }
                        }
                    }.font(.caption)
                }
            } else {
                Text("Scanning text, faces, QR codes…").font(.caption).foregroundStyle(.secondary)
            }

            Divider()
            Picker("Format", selection: $model.format) {
                ForEach(ExportFormat.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            if model.format.lossy { slider("Quality", value: $model.quality, range: 0.3...1) }
            Toggle("Half size (1× from Retina)", isOn: $model.exportAt1x)
            Text(model.status).font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Copy") { model.copyImage() }.keyboardShortcut("c").buttonStyle(.borderedProminent)
                Button("Save") { model.saveToFolder() }.keyboardShortcut("s").help("Save to \(Prefs.saveFolder.lastPathComponent) (⌘S)")
                Button("Save As…") { model.save() }.keyboardShortcut("s", modifiers: [.command, .shift])
                Button("Pin") { model.pin() }.keyboardShortcut("p").help("Float on screen (⌘P)")
            }
        }
    }

    private func swatch(_ i: Int) -> some View {
        let colors = Background.all[i].colors.map { Color(cgColor: $0) }
        return Button { model.style.background = i } label: {
            RoundedRectangle(cornerRadius: 6)
                .fill(LinearGradient(colors: colors.isEmpty ? [.clear] : colors, startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay { if colors.isEmpty { Image(systemName: "circle.slash").foregroundStyle(.secondary) } }
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(model.style.background == i ? Color.accentColor : .gray.opacity(0.3),
                                                                 lineWidth: model.style.background == i ? 2.5 : 1))
                .frame(width: 38, height: 38)
        }
        .buttonStyle(.plain)
        .help(Background.all[i].name)
    }

    private func slider<V: BinaryFloatingPoint>(_ title: String, value: Binding<V>, range: ClosedRange<V>) -> some View where V.Stride: BinaryFloatingPoint {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.subheadline)
            Slider(value: value, in: range)
        }
    }
}

/// Keeps itself alive while open (no NSWindowController needed).
final class EditorWindow: NSWindow {
    private static var open: Set<EditorWindow> = []
    private var model: EditorModel?

    static func show(_ shot: CGImage, historyURL: URL? = nil) {
        let window = EditorWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 760),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        let model = EditorModel(shot: shot, historyURL: historyURL)
        window.model = model
        window.title = "ShotPolish"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: EditorView(model: model))
        window.center()
        open.insert(window)
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()   // activate() is only a request after screencapture hands focus back
    }

    override func close() {
        model?.persist()
        super.close()
        Self.open.remove(self)
    }
}
