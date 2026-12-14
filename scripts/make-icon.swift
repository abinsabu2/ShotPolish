// Draws the ShotPolish app icon at every size and writes Resources/AppIcon.icns.
// Run from the project folder: swift scripts/make-icon.swift
// Grid follows macOS (and HaloNotch): 1024 canvas, 824 body inset 100, 185 corner radius.
import AppKit

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

func roundedRect(_ r: CGRect, _ radius: CGFloat) -> CGPath { CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil) }

/// One size, drawn directly (not downsampled) so small sizes stay crisp; details drop out below 64/128 px.
func icon(_ px: Int) -> CGImage {
    let s = CGFloat(px) / 1024
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.scaleBy(x: s, y: s)   // draw in 1024 units; shadow values are device pixels, hence × s

    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10 * s), blur: 24 * s, color: rgb(0x000000, 0.35))
    ctx.addPath(roundedRect(body, 185))
    ctx.setFillColor(rgb(0x000000))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(roundedRect(body, 185))
    ctx.clip()
    let gradient = CGGradient(colorsSpace: nil, colors: [rgb(0x4F46E5), rgb(0x9333EA), rgb(0xF0568C)] as CFArray, locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 100, y: 924), end: CGPoint(x: 924, y: 100), options: [])
    let glow = CGGradient(colorsSpace: nil, colors: [rgb(0xFFFFFF, 0.28), rgb(0xFFFFFF, 0)] as CFArray, locations: [0, 1])!
    ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 330, y: 860), startRadius: 0, endCenter: CGPoint(x: 330, y: 860), endRadius: 520, options: [])

    // Viewfinder brackets.
    let frame = CGRect(x: 214, y: 244, width: 596, height: 512), arm: CGFloat = 118
    ctx.setStrokeColor(rgb(0xFFFFFF, 0.95))
    ctx.setLineWidth(px <= 32 ? 56 : 38)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    for (corner, dx, dy) in [(CGPoint(x: frame.minX, y: frame.maxY), 1.0, -1.0), (CGPoint(x: frame.maxX, y: frame.maxY), -1.0, -1.0),
                             (CGPoint(x: frame.minX, y: frame.minY), 1.0, 1.0), (CGPoint(x: frame.maxX, y: frame.minY), -1.0, 1.0)] {
        ctx.move(to: CGPoint(x: corner.x, y: corner.y + dy * arm))
        ctx.addLine(to: corner)
        ctx.addLine(to: CGPoint(x: corner.x + dx * arm, y: corner.y))
    }
    ctx.strokePath()

    // The polished screenshot: a white card with a soft shadow.
    let card = CGRect(x: 318, y: 352, width: 388, height: 296)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -14 * s), blur: 34 * s, color: rgb(0x1E1B4B, 0.45))
    ctx.addPath(roundedRect(card, 34))
    ctx.setFillColor(rgb(0xFFFFFF))
    ctx.fillPath()
    ctx.restoreGState()
    if px >= 64 {
        for (i, hex) in [UInt32(0xFF5F57), 0xFEBC2E, 0x28C840].enumerated() {   // window controls
            ctx.setFillColor(rgb(hex))
            ctx.fillEllipse(in: CGRect(x: card.minX + 30 + CGFloat(i) * 40, y: card.maxY - 54, width: 26, height: 26))
        }
    }
    if px >= 128 {
        let bars: [(CGFloat, CGFloat, UInt32)] = [(card.maxY - 112, 250, 0xC7D2FE), (card.maxY - 158, 300, 0xE0E7FF), (card.maxY - 204, 200, 0xE0E7FF)]
        for (y, width, hex) in bars {
            ctx.addPath(roundedRect(CGRect(x: card.minX + 32, y: y, width: width, height: 26), 13))
            ctx.setFillColor(rgb(hex))
            ctx.fillPath()
        }
    }

    // Sparkle: the "polish".
    if px >= 32 {
        let c = CGPoint(x: 726, y: 668), r: CGFloat = 92, w: CGFloat = 22
        ctx.move(to: CGPoint(x: c.x, y: c.y + r))
        for (p, q) in [(CGPoint(x: c.x + w, y: c.y + w), CGPoint(x: c.x + r, y: c.y)), (CGPoint(x: c.x + w, y: c.y - w), CGPoint(x: c.x, y: c.y - r)),
                       (CGPoint(x: c.x - w, y: c.y - w), CGPoint(x: c.x - r, y: c.y)), (CGPoint(x: c.x - w, y: c.y + w), CGPoint(x: c.x, y: c.y + r))] {
            ctx.addQuadCurve(to: q, control: p)
        }
        ctx.closePath()
        ctx.setShadow(offset: .zero, blur: 18 * s, color: rgb(0xFFFFFF, 0.8))
        ctx.setFillColor(rgb(0xFFF7D6))
        ctx.fillPath()
    }
    ctx.restoreGState()
    return ctx.makeImage()!
}

func png(_ image: CGImage, _ url: URL) {
    let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    precondition(CGImageDestinationFinalize(dest), "write \(url.path)")
}

let output = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "Resources/AppIcon.icns")
let iconset = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try! FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    png(icon(base), iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    png(icon(base * 2), iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", output.path]
try! iconutil.run()
iconutil.waitUntilExit()
precondition(iconutil.terminationStatus == 0, "iconutil failed")
print("Wrote \(output.path) (preview PNGs: \(iconset.path))")
