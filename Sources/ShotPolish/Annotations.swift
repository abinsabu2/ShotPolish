import AppKit

enum Tool: String, CaseIterable {
    case select, arrow, line, rect, ellipse, pencil, marker, text, number, censor, spotlight, measure, crop, picker

    var symbol: String {
        switch self {
        case .select: "cursorarrow"
        case .arrow: "arrow.up.right"
        case .line: "line.diagonal"
        case .rect: "rectangle"
        case .ellipse: "circle"
        case .pencil: "pencil"
        case .marker: "highlighter"
        case .text: "textformat"
        case .number: "1.circle"
        case .censor: "eye.slash"
        case .spotlight: "light.max"
        case .measure: "ruler"
        case .crop: "crop"
        case .picker: "eyedropper"
        }
    }

    /// Single-key shortcut while the editor is focused.
    var key: Character {
        switch self {
        case .select: "s"
        case .arrow: "a"
        case .line: "l"
        case .rect: "r"
        case .ellipse: "o"
        case .pencil: "p"
        case .marker: "m"
        case .text: "t"
        case .number: "n"
        case .censor: "b"
        case .spotlight: "h"
        case .measure: "u"
        case .crop: "c"
        case .picker: "i"
        }
    }

    var label: String { self == .picker ? "Color Sampler" : rawValue.capitalized }
    var kind: Annotation.Kind? { Annotation.Kind(rawValue: rawValue) }
}

enum CensorMode: String, CaseIterable, Codable {
    case solid = "Solid", pixelate = "Pixelate", blur = "Blur"
}

struct RGBA: Codable, Equatable {
    var r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat = 1

    static let palette = [RGBA(r: 1, g: 0.23, b: 0.19), RGBA(r: 1, g: 0.58, b: 0), RGBA(r: 1, g: 0.8, b: 0),
                          RGBA(r: 0.2, g: 0.78, b: 0.35), RGBA(r: 0, g: 0.48, b: 1), RGBA(r: 0.69, g: 0.32, b: 0.87),
                          RGBA(r: 0, g: 0, b: 0), RGBA(r: 1, g: 1, b: 1)]

    init(r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat = 1) { (self.r, self.g, self.b, self.a) = (r, g, b, a) }

    init(_ color: CGColor) {
        let c = color.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil)?.components ?? [0, 0, 0, 1]
        self.init(r: c[0], g: c[min(1, c.count - 1)], b: c[min(2, c.count - 1)], a: c.last ?? 1)
    }

    var cg: CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
    var hex: String { String(format: "#%02X%02X%02X", Int((r * 255).rounded()), Int((g * 255).rounded()), Int((b * 255).rounded())) }
    var isLight: Bool { 0.299 * r + 0.587 * g + 0.114 * b > 0.6 }
}

/// One mark on the screenshot. Points are content pixels, top-left origin.
struct Annotation: Codable, Equatable {
    enum Kind: String, Codable { case arrow, line, rect, ellipse, pencil, marker, text, number, censor, spotlight, measure }

    var kind: Kind
    var points: [CGPoint]
    var color: RGBA
    var width: CGFloat
    var filled = false
    var text = ""
    var censor = CensorMode.solid

    var start: CGPoint { points[0] }
    var end: CGPoint { points[points.count - 1] }
    var rect: CGRect { CGRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x), height: abs(end.y - start.y)) }

    var label: NSAttributedString {
        let size = kind == .number ? width * 3.2 : kind == .measure ? width * 3 : width * 5
        let ink = (filled || kind == .number || kind == .measure) ? (color.isLight ? NSColor.black : NSColor.white) : NSColor(cgColor: color.cg)!
        return NSAttributedString(string: kind == .measure ? "\(Int(hypot(end.x - start.x, end.y - start.y).rounded())) px" : text,
                                  attributes: [.font: NSFont.systemFont(ofSize: size, weight: .semibold), .foregroundColor: ink])
    }

    var bounds: CGRect {
        switch kind {
        case .text:
            return CGRect(origin: start, size: label.size()).insetBy(dx: -width, dy: -width)
        case .number:
            let r = width * 3
            return CGRect(x: start.x - r, y: start.y - r, width: 2 * r, height: 2 * r)
        case .pencil, .marker:
            let xs = points.map(\.x), ys = points.map(\.y)
            return CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!).insetBy(dx: -width, dy: -width)
        default:
            return rect.insetBy(dx: -width, dy: -width)
        }
    }

    func moved(by d: CGSize) -> Annotation {
        var copy = self
        copy.points = points.map { CGPoint(x: $0.x + d.width, y: $0.y + d.height) }
        return copy
    }
}

enum Painter {
    struct Layers { var pixelated: CGImage?; var blurred: CGImage? }

    /// Draws into a top-left-origin context in content pixels. Censors first, then the spotlight dim, then marks on top.
    static func draw(_ list: [Annotation], in ctx: CGContext, contentSize: CGSize, layers: Layers) {
        for a in list where a.kind == .censor { censor(a, in: ctx, layers: layers) }
        let spots = list.filter { $0.kind == .spotlight }
        if !spots.isEmpty {
            ctx.saveGState()
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            ctx.setFillColor(CGColor(gray: 0, alpha: 0.55))
            ctx.fill(CGRect(origin: .zero, size: contentSize))
            ctx.setBlendMode(.clear)
            for s in spots {
                ctx.addPath(CGPath(roundedRect: s.rect, cornerWidth: s.width * 2, cornerHeight: s.width * 2, transform: nil))
                ctx.fillPath()
            }
            ctx.endTransparencyLayer()
            ctx.restoreGState()
        }
        for a in list where a.kind != .censor && a.kind != .spotlight { mark(a, in: ctx) }
    }

    /// Topmost annotation under `p`.
    static func hit(_ list: [Annotation], at p: CGPoint) -> Int? {
        list.indices.last { list[$0].bounds.insetBy(dx: -list[$0].width, dy: -list[$0].width).contains(p) }
    }

    private static func censor(_ a: Annotation, in ctx: CGContext, layers: Layers) {
        let layer = a.censor == .pixelate ? layers.pixelated : a.censor == .blur ? layers.blurred : nil
        ctx.saveGState()
        ctx.clip(to: a.rect)
        if let layer {
            Renderer.drawImage(layer, in: ctx)
        } else {   // solid: pixelated or blurred text can sometimes be reconstructed, a fill cannot
            ctx.setFillColor(CGColor(gray: 0.12, alpha: 1))
            ctx.fill(a.rect)
        }
        ctx.restoreGState()
    }

    private static func mark(_ a: Annotation, in ctx: CGContext) {
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.setStrokeColor(a.color.cg)
        ctx.setFillColor(a.color.cg)
        ctx.setLineWidth(a.width)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        switch a.kind {
        case .arrow:
            let angle = atan2(a.end.y - a.start.y, a.end.x - a.start.x)
            let head = max(a.width * 4, 10), spread = CGFloat.pi / 7
            let tip = a.end
            ctx.move(to: a.start)
            ctx.addLine(to: CGPoint(x: tip.x - head * 0.8 * cos(angle), y: tip.y - head * 0.8 * sin(angle)))
            ctx.strokePath()
            ctx.move(to: tip)
            ctx.addLine(to: CGPoint(x: tip.x - head * cos(angle - spread), y: tip.y - head * sin(angle - spread)))
            ctx.addLine(to: CGPoint(x: tip.x - head * cos(angle + spread), y: tip.y - head * sin(angle + spread)))
            ctx.closePath()
            ctx.fillPath()
        case .line:
            ctx.move(to: a.start)
            ctx.addLine(to: a.end)
            ctx.strokePath()
        case .rect:
            let path = CGPath(roundedRect: a.rect, cornerWidth: a.width, cornerHeight: a.width, transform: nil)
            ctx.addPath(path)
            a.filled ? ctx.fillPath() : ctx.strokePath()
        case .ellipse:
            a.filled ? ctx.fillEllipse(in: a.rect) : ctx.strokeEllipse(in: a.rect)
        case .pencil, .marker:
            if a.kind == .marker {
                ctx.setStrokeColor(a.color.cg.copy(alpha: 0.4)!)
                ctx.setLineWidth(a.width * 4)
                ctx.setLineCap(.butt)
            }
            ctx.addLines(between: a.points)
            ctx.strokePath()
        case .text:
            let label = a.label
            if a.filled {
                let box = CGRect(origin: a.start, size: label.size()).insetBy(dx: -a.width, dy: -a.width / 2)
                ctx.addPath(CGPath(roundedRect: box, cornerWidth: a.width, cornerHeight: a.width, transform: nil))
                ctx.fillPath()
            }
            drawText(label, at: a.start, in: ctx)
        case .number:
            let r = a.width * 3
            ctx.fillEllipse(in: CGRect(x: a.start.x - r, y: a.start.y - r, width: 2 * r, height: 2 * r))
            let size = a.label.size()
            drawText(a.label, at: CGPoint(x: a.start.x - size.width / 2, y: a.start.y - size.height / 2), in: ctx)
        case .measure:
            ctx.setLineWidth(max(1, a.width / 2))
            ctx.move(to: a.start)
            ctx.addLine(to: a.end)
            let angle = atan2(a.end.y - a.start.y, a.end.x - a.start.x) + .pi / 2
            let tick = CGPoint(x: cos(angle) * a.width * 2, y: sin(angle) * a.width * 2)
            for p in [a.start, a.end] {
                ctx.move(to: CGPoint(x: p.x - tick.x, y: p.y - tick.y))
                ctx.addLine(to: CGPoint(x: p.x + tick.x, y: p.y + tick.y))
            }
            ctx.strokePath()
            let label = a.label, size = label.size()
            let origin = CGPoint(x: (a.start.x + a.end.x - size.width) / 2, y: (a.start.y + a.end.y - size.height) / 2)
            let pill = CGRect(origin: origin, size: size).insetBy(dx: -a.width, dy: -a.width / 3)
            ctx.addPath(CGPath(roundedRect: pill, cornerWidth: pill.height / 2, cornerHeight: pill.height / 2, transform: nil))
            ctx.fillPath()
            drawText(label, at: origin, in: ctx)
        case .censor, .spotlight:
            break
        }
    }

    private static func drawText(_ text: NSAttributedString, at p: CGPoint, in ctx: CGContext) {
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        text.draw(at: p)
        NSGraphicsContext.restoreGraphicsState()
    }
}
