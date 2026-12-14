import CoreGraphics

struct Background {
    let name: String
    let colors: [CGColor]   // empty = transparent, one = solid, more = diagonal gradient

    static let all: [Background] = [
        Background(name: "Dusk", colors: [rgb(0xFF7E5F), rgb(0xFEB47B)]),
        Background(name: "Lagoon", colors: [rgb(0x2E3192), rgb(0x1BFFFF)]),
        Background(name: "Mint", colors: [rgb(0x43E97B), rgb(0x38F9D7)]),
        Background(name: "Violet", colors: [rgb(0x7F00FF), rgb(0xE100FF)]),
        Background(name: "Cotton", colors: [rgb(0xFFDEE9), rgb(0xB5FFFC)]),
        Background(name: "Deep Sea", colors: [rgb(0x0F2027), rgb(0x2C5364)]),
        Background(name: "Aurora", colors: [rgb(0x00C9FF), rgb(0x92FE9D)]),
        Background(name: "Rose", colors: [rgb(0xF857A6), rgb(0xFF5858)]),
        Background(name: "Sky", colors: [rgb(0xA1C4FD), rgb(0xC2E9FB)]),
        Background(name: "Lime", colors: [rgb(0xD4FC79), rgb(0x96E6A1)]),
        Background(name: "Flare", colors: [rgb(0xF12711), rgb(0xF5AF19)]),
        Background(name: "Royal", colors: [rgb(0x141E30), rgb(0x243B55)]),
        Background(name: "Candy", colors: [rgb(0xFC5C7D), rgb(0x6A82FB)]),
        Background(name: "Ember", colors: [rgb(0xFF512F), rgb(0xDD2476)]),
        Background(name: "Ice", colors: [rgb(0xE0EAFC), rgb(0xCFDEF3)]),
        Background(name: "Forest", colors: [rgb(0x134E5E), rgb(0x71B280)]),
        Background(name: "Citrus", colors: [rgb(0xFDC830), rgb(0xF37335)]),
        Background(name: "Sunrise", colors: [rgb(0xFF9A8B), rgb(0xFF6A88), rgb(0xFF99AC)]),
        Background(name: "Graphite", colors: [rgb(0x232526), rgb(0x414345)]),
        Background(name: "Light", colors: [rgb(0xF2F2F7)]),
        Background(name: "Dark", colors: [rgb(0x1C1C1E)]),
        Background(name: "White", colors: [rgb(0xFFFFFF)]),
        Background(name: "Black", colors: [rgb(0x000000)]),
        Background(name: "None", colors: []),
    ]

    static func rgb(_ hex: UInt32) -> CGColor {
        CGColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

enum Aspect: String, CaseIterable, Codable {
    case auto = "Auto", square = "1:1", wide = "16:9", classic = "4:3", tall = "9:16"

    var ratio: CGFloat? {   // width / height
        switch self {
        case .auto: nil
        case .square: 1
        case .wide: 16.0 / 9
        case .classic: 4.0 / 3
        case .tall: 9.0 / 16
        }
    }
}

struct Style: Codable, Equatable {
    var background = 0              // index into Background.all
    var padding: CGFloat = 0.08     // × longer side of the visible area
    var cornerRadius: CGFloat = 0.02 // × shorter side
    var shadow: CGFloat = 0.5       // opacity 0…1
    var aspect = Aspect.auto
    var windowFrame = false         // title bar with traffic lights
}

/// Where things sit on the output canvas (CG coordinates: bottom-left origin, pixels at scale 1).
struct Layout {
    let visible: CGRect          // cropped part of the content, content pixels (top-left origin)
    let padding: CGFloat
    let canvas: CGSize
    let frame: CGRect            // rounded card: title bar (optional) + visible content
    let shot: CGRect             // visible content on the canvas
    let contentOrigin: CGPoint   // canvas position of content pixel (0, 0); content y grows downward

    init(contentSize: CGSize, crop: CGRect?, style: Style) {
        let full = CGRect(origin: .zero, size: contentSize)
        let cropped = crop.map { $0.standardized.integral.intersection(full) } ?? full
        visible = cropped.isEmpty ? full : cropped
        let w = visible.width, h = visible.height
        padding = (max(w, h) * style.padding).rounded()
        let title = style.windowFrame ? max(20, (w * 0.02).rounded()) : 0
        var canvas = CGSize(width: w + 2 * padding, height: h + title + 2 * padding)
        if let ratio = style.aspect.ratio {   // grow one side, never crop
            if canvas.width / canvas.height < ratio { canvas.width = (canvas.height * ratio).rounded() }
            else { canvas.height = (canvas.width / ratio).rounded() }
        }
        self.canvas = canvas
        frame = CGRect(x: ((canvas.width - w) / 2).rounded(), y: ((canvas.height - h - title) / 2).rounded(), width: w, height: h + title)
        shot = CGRect(x: frame.minX, y: frame.minY, width: w, height: h)
        contentOrigin = CGPoint(x: shot.minX - visible.minX, y: shot.maxY + visible.minY)
    }

    func content(fromCanvas p: CGPoint) -> CGPoint { CGPoint(x: p.x - contentOrigin.x, y: contentOrigin.y - p.y) }
    func canvas(fromContent p: CGPoint) -> CGPoint { CGPoint(x: contentOrigin.x + p.x, y: contentOrigin.y - p.y) }
}

enum Renderer {
    /// Content (cropped) on its background, at canvas size × `scale`.
    /// `overlay` draws on top of the content in content pixels, top-left origin.
    static func render(_ content: CGImage, crop: CGRect? = nil, style: Style, scale: CGFloat = 1,
                       overlay: (CGContext) -> Void = { _ in }) -> CGImage? {
        let layout = Layout(contentSize: CGSize(width: content.width, height: content.height), crop: crop, style: style)
        let canvas = layout.canvas
        guard let ctx = CGContext(data: nil, width: Int((canvas.width * scale).rounded()), height: Int((canvas.height * scale).rounded()),
                                  bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        ctx.interpolationQuality = .high

        let colors = Background.all[min(style.background, Background.all.count - 1)].colors
        if colors.count == 1 {
            ctx.setFillColor(colors[0])
            ctx.fill(CGRect(origin: .zero, size: canvas))
        } else if colors.count > 1, let gradient = CGGradient(colorsSpace: nil, colors: colors as CFArray, locations: nil) {
            ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: canvas.height), end: CGPoint(x: canvas.width, y: 0), options: [])
        }

        let radius = min(layout.visible.width, layout.visible.height) * style.cornerRadius
        let clip = CGPath(roundedRect: layout.frame, cornerWidth: radius, cornerHeight: radius, transform: nil)

        // Shadow follows the layer's alpha, so transparent window corners stay shadow-free.
        // Shadow values are in device pixels (not scaled by the CTM), hence × scale.
        ctx.saveGState()
        if style.shadow > 0 && layout.padding > 0 {
            ctx.setShadow(offset: CGSize(width: 0, height: -layout.padding * 0.12 * scale), blur: layout.padding * 0.5 * scale,
                          color: CGColor(gray: 0, alpha: style.shadow))
        }
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        ctx.saveGState()
        ctx.addPath(clip)
        ctx.clip()
        if style.windowFrame { drawTitleBar(in: ctx, layout: layout) }
        ctx.clip(to: layout.shot)
        ctx.translateBy(x: layout.contentOrigin.x, y: layout.contentOrigin.y)
        ctx.scaleBy(x: 1, y: -1)   // content pixels, top-left origin
        drawImage(content, in: ctx)
        overlay(ctx)
        ctx.restoreGState()
        ctx.endTransparencyLayer()
        ctx.restoreGState()
        return ctx.makeImage()
    }

    /// Draws `image` at (0, 0) in a top-left-origin context.
    static func drawImage(_ image: CGImage, in ctx: CGContext) {
        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(image.height))
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        ctx.restoreGState()
    }

    private static func drawTitleBar(in ctx: CGContext, layout: Layout) {
        let bar = CGRect(x: layout.frame.minX, y: layout.shot.maxY, width: layout.frame.width, height: layout.frame.height - layout.shot.height)
        ctx.setFillColor(CGColor(gray: 0.93, alpha: 1))
        ctx.fill(bar)
        let d = bar.height * 0.43
        for (i, hex) in [UInt32(0xFF5F57), 0xFEBC2E, 0x28C840].enumerated() {
            let x = bar.minX + bar.height * (0.6 + 0.72 * CGFloat(i))
            ctx.setFillColor(Background.rgb(hex))
            ctx.fillEllipse(in: CGRect(x: x - d / 2, y: bar.midY - d / 2, width: d, height: d))
        }
    }
}
