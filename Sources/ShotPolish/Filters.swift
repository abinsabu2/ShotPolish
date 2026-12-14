import CoreImage
import Vision

enum Effect: String, CaseIterable, Codable {
    case none = "None", noir = "Noir", mono = "Mono", sepia = "Sepia", chrome = "Chrome",
         fade = "Fade", instant = "Instant", vivid = "Vivid", process = "Process"

    func apply(_ image: CIImage) -> CIImage {
        switch self {
        case .none: image
        case .sepia: image.applyingFilter("CISepiaTone", parameters: [kCIInputIntensityKey: 0.9])
        case .vivid: image.applyingFilter("CIVibrance", parameters: ["inputAmount": 0.8])
        default: image.applyingFilter("CIPhotoEffect" + rawValue)
        }
    }
}

/// Non-destructive image edits, applied to the screenshot before annotations.
struct Adjust: Codable, Equatable {
    var flipH = false, flipV = false, invert = false, removeBackground = false
    var brightness: CGFloat = 0, contrast: CGFloat = 1, saturation: CGFloat = 1, sharpness: CGFloat = 0
    var effect = Effect.none
}

enum Filters {
    private static let context = CIContext(options: [.outputColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])

    static func apply(_ adjust: Adjust, to image: CGImage, cutout: CGImage?) -> CGImage {
        let source = adjust.removeBackground ? cutout ?? image : image
        var edited = adjust
        edited.removeBackground = false
        guard edited != Adjust() else { return source }

        var ci = CIImage(cgImage: source)
        if adjust.flipH { ci = ci.oriented(.upMirrored) }
        if adjust.flipV { ci = ci.oriented(.downMirrored) }
        let extent = ci.extent
        if adjust.invert { ci = ci.applyingFilter("CIColorInvert") }
        ci = adjust.effect.apply(ci)
        if adjust.brightness != 0 || adjust.contrast != 1 || adjust.saturation != 1 {
            ci = ci.applyingFilter("CIColorControls", parameters: [kCIInputBrightnessKey: adjust.brightness,
                                                                   kCIInputContrastKey: adjust.contrast,
                                                                   kCIInputSaturationKey: adjust.saturation])
        }
        if adjust.sharpness > 0 { ci = ci.applyingFilter("CISharpenLuminance", parameters: [kCIInputSharpnessKey: adjust.sharpness]) }
        return context.createCGImage(ci, from: extent) ?? source
    }

    static func pixelated(_ image: CGImage) -> CGImage? {
        let ci = CIImage(cgImage: image)
        let block = max(8, CGFloat(max(image.width, image.height)) / 60)
        let out = ci.applyingFilter("CIPixellate", parameters: [kCIInputScaleKey: block, kCIInputCenterKey: CIVector(x: 0, y: 0)])
        return context.createCGImage(out, from: ci.extent)
    }

    static func blurred(_ image: CGImage) -> CGImage? {
        let ci = CIImage(cgImage: image)
        let out = ci.clampedToExtent().applyingGaussianBlur(sigma: Double(max(image.width, image.height)) / 80)
        return context.createCGImage(out, from: ci.extent)
    }

    /// Subject cut out of its background (Vision, macOS 14+). Nil when no subject is found.
    static func removeBackground(_ image: CGImage) -> CGImage? {
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: image)
        guard (try? handler.perform([request])) != nil, let result = request.results?.first,
              let buffer = try? result.generateMaskedImage(ofInstances: result.allInstances, from: handler, croppedToInstancesExtent: false)
        else { return nil }
        let ci = CIImage(cvPixelBuffer: buffer)
        return context.createCGImage(ci, from: ci.extent)
    }

    /// Color of one pixel (top-left origin), un-premultiplied sRGB.
    static func pixel(_ image: CGImage, at p: CGPoint) -> RGBA? {
        let x = Int(p.x), y = Int(p.y)
        guard x >= 0, y >= 0, x < image.width, y < image.height else { return nil }
        var px = [UInt8](repeating: 0, count: 4)
        let ok = px.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            ctx.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
            return true
        }
        guard ok else { return nil }
        let a = CGFloat(px[3]) / 255
        guard a > 0 else { return RGBA(r: 0, g: 0, b: 0, a: 0) }
        return RGBA(r: CGFloat(px[0]) / 255 / a, g: CGFloat(px[1]) / 255 / a, b: CGFloat(px[2]) / 255 / a, a: a)
    }
}
