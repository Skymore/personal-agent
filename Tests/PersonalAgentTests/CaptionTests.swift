import SwiftUI

@MainActor
func captionLayoutChecks() {
    let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let external = CGRect(x: -1920, y: 150, width: 1920, height: 1080)
    let saved = CGRect(x: -1600, y: 500, width: 720, height: 150)
    precondition(Windows.visibleFrame(saved, on: [primary, external]) == saved)
    precondition(Windows.visibleFrame(saved, on: [primary]) == CGRect(x: 360, y: 65, width: 720, height: 150))
    let across = CGRect(x: -600, y: 100, width: 720, height: 150)
    precondition(Windows.visibleFrame(across, on: [primary, external]) == CGRect(x: -720, y: 150, width: 720, height: 150))
    let large = CGRect(x: 100, y: 200, width: 1600, height: 1200)
    precondition(Windows.visibleFrame(large, on: [primary]) == primary)
    let long = String(repeating: "Long sentence ", count: 10)
    let translated = String(repeating: "合成字幕", count: 20)
    let rows = [Cue(id: "first", time: 0, end: 6, track: .system, text: long, translation: translated),
                Cue(id: "last", time: 6, end: 12, track: .mic, text: long, translation: translated)]
    for mode in ["source", "target", "both"] {
        for size: CGFloat in [14, 20, 32] {
            let view = CaptionLines(cues: rows, mode: mode, size: size)
                .foregroundStyle(.white).background(.black)
            let renderer = ImageRenderer(content: view)
            renderer.proposedSize = ProposedViewSize(width: 328, height: 94)
            guard let image = renderer.cgImage else { preconditionFailure("caption rendering") }
            precondition(image.width <= 328 && image.height <= 94 && image.height > 0,
                         "caption layout \(mode) \(size) pt \(image.width) × \(image.height)")
            let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                    bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
            var originals = 0, translations = 0
            // Exclude the speaker label on the left.
            for y in 0..<image.height {
                for x in 105..<image.width {
                    let at = (y * image.width + x) * 4
                    let red = Int(bytes[at]), green = Int(bytes[at + 1])
                    if red > 170 && abs(red - green) < 10 { originals += 1 }
                    if green > 120 && green - red > 50 { translations += 1 }
                }
            }
            precondition((originals > 10) == (mode != "target") && (translations > 10) == (mode != "source"),
                         "caption colors \(mode) at \(size) pt: \(originals) original, \(translations) translated")
        }
    }
    print("PASS caption placement after display changes and compact bilingual rendering")
}
