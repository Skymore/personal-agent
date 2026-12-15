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
    for scheme in [ColorScheme.light, .dark] {
        for mode in ["source", "target", "both"] {
            for size: CGFloat in [14, 20, 32] {
                let view = CaptionLines(cues: rows, mode: mode, size: size)
                    .foregroundStyle(.primary).background(scheme == .dark ? Color.black : .white)
                    .environment(\.colorScheme, scheme)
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
                var originals = 0, translations = 0, nearLabel = 0
                // Short speaker names leave room for text before the maximum label width.
                for y in 0..<image.height {
                    for x in 0..<image.width {
                        let at = (y * image.width + x) * 4
                        let red = Int(bytes[at]), green = Int(bytes[at + 1])
                        if (scheme == .dark ? red > 170 : red < 85) && abs(red - green) < 10 {
                            if x >= 105 { originals += 1 }
                            if x < 92 { nearLabel += 1 }
                        }
                        if x >= 105 && green - red > 45 { translations += 1 }
                    }
                }
                if mode != "target" { precondition(nearLabel > 10, "short speaker label consumed full width") }
                precondition((originals > 10) == (mode != "target") && (translations > 10) == (mode != "source"),
                             "caption colors \(scheme) \(mode) at \(size) pt: \(originals) original, \(translations) translated")
            }
        }
    }
    // The default header and padding leave about 110 points for both bilingual rows.
    let short = rows.map { Cue(id: $0.id, time: $0.time, end: $0.end, track: $0.track, text: "Friday", translation: "周五") }
    let normal = ImageRenderer(content: CaptionLines(cues: short, mode: "both", size: 20))
    normal.proposedSize = ProposedViewSize(width: 328, height: 110)
    guard let image = normal.cgImage else { preconditionFailure("default caption rendering") }
    precondition(image.height >= 80 && image.height <= 110, "missing bilingual row at default text size")
    print("PASS caption placement after display changes and compact bilingual rendering")
}

@MainActor
func inputMeterChecks() {
    let meters = AudioMeters()
    func check(_ track: Track, _ now: Double, _ expected: InputLevel, muted: Bool = false, paused: Bool = false) {
        let actual = meters.reading(track, at: now, paused: paused, muted: muted)
        precondition(actual == expected, "meter \(track) \(now): \(actual)")
    }
    check(.system, 0, .waiting)
    meters.record([0, 0], track: .system, at: 1)
    meters.record([0, 512, Int16.min], track: .mic, at: 1)
    check(.system, 1, .signal(0))
    check(.mic, 1, .signal(6))
    check(.mic, 1, .muted, muted: true)
    check(.system, 1, .signal(0), muted: true)
    check(.mic, 1, .paused, paused: true)
    check(.system, 1, .paused, paused: true)
    meters.record([0], track: .mic, at: 1.25)
    check(.mic, 1.25, .signal(3))
    check(.mic, 1.5, .signal(0))
    meters.record([], track: .system, at: 2)
    check(.system, 2.5, .waiting)
    meters.record([-2048], track: .system, at: 3)
    check(.system, 3, .signal(4))
    meters.reset(.mic)
    check(.mic, 3, .waiting)
    check(.system, 3, .signal(4))
    for level in [InputLevel.waiting, .paused, .muted, .signal(0), .signal(3), .signal(6)] {
        let view = InputGauge(track: .mic, level: level).foregroundStyle(.white).background(.black)
        guard let image = ImageRenderer(content: view).cgImage else { preconditionFailure("input gauge") }
        precondition(image.width <= 48 && image.height <= 18, "meter layout \(image.width) × \(image.height)")
        let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
        let mint = (0..<image.width * image.height).filter { pixel in
            Int(bytes[pixel * 4 + 1]) - Int(bytes[pixel * 4]) > 50
        }.count
        if case .signal(let bars) = level { precondition((bars * 20...bars * 30).contains(mint), "lit pixels \(mint)") }
        else { precondition(mint == 0) }
    }
    print("PASS independent mic and system levels, silence, expiry, reset and native gauge rendering")
}
