import Foundation
import Vision

/// On-device Vision pass: OCR text, sensitive strings, faces and QR/barcodes.
enum Redactor {
    struct Scan {
        var text: String
        var sensitive: [CGRect]   // screenshot pixels, top-left origin
        var faces: [CGRect]       // same
        var codes: [String]       // QR / barcode payloads
    }

    private static let patterns: [NSRegularExpression] = [
        try! NSDataDetector(types: NSTextCheckingResult.CheckingType.phoneNumber.rawValue),
        try! NSRegularExpression(pattern: #"[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#, options: .caseInsensitive),   // email
        try! NSRegularExpression(pattern: #"\b(?:\d{1,3}\.){3}\d{1,3}\b"#),                                     // IPv4
        try! NSRegularExpression(pattern: #"\b(?:\d[ -]?){12,18}\d\b"#),                                        // card number
        try! NSRegularExpression(pattern: #"\b\d{3}-\d{2}-\d{4}\b"#),                                           // US SSN
        try! NSRegularExpression(pattern: #"\b(?:sk|pk|rk|ghp|gho|github_pat|xox[abpr]|AKIA|AIza)[A-Za-z0-9_\-]{12,}"#), // API keys
    ]

    static func scan(_ image: CGImage) -> Scan {
        let text = VNRecognizeTextRequest()
        text.recognitionLevel = .accurate
        text.usesLanguageCorrection = false   // keep emails/keys verbatim
        text.automaticallyDetectsLanguage = true
        let faces = VNDetectFaceRectanglesRequest()
        let codes = VNDetectBarcodesRequest()
        try? VNImageRequestHandler(cgImage: image).perform([text, faces, codes])

        let w = CGFloat(image.width), h = CGFloat(image.height)
        // Vision: normalized, bottom-left origin → pixels, top-left origin
        func pixels(_ box: CGRect) -> CGRect { CGRect(x: box.minX * w, y: (1 - box.maxY) * h, width: box.width * w, height: box.height * h) }

        var lines: [String] = [], sensitive: [CGRect] = []
        for observation in text.results ?? [] {
            guard let candidate = observation.topCandidates(1).first else { continue }
            lines.append(candidate.string)
            for range in sensitiveRanges(in: candidate.string) {
                guard let box = (try? candidate.boundingBox(for: range))?.boundingBox else { continue }
                sensitive.append(pixels(box))
            }
        }
        var payloads: [String] = []
        for code in codes.results ?? [] {
            if let s = code.payloadStringValue, !payloads.contains(s) { payloads.append(s) }
        }
        return Scan(text: lines.joined(separator: "\n"), sensitive: sensitive,
                    faces: (faces.results ?? []).map { pixels($0.boundingBox) }, codes: payloads)
    }

    static func sensitiveRanges(in text: String) -> [Range<String.Index>] {
        let all = NSRange(text.startIndex..., in: text)
        return patterns.flatMap { $0.matches(in: text, range: all) }.compactMap { Range($0.range, in: text) }
    }
}
