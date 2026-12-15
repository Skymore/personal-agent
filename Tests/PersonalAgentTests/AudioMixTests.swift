import AVFoundation

func mixedPCM(_ timeline: AVAsset, mix: AVAudioMix? = nil) async throws -> [Int16] {
    let tracks = try await timeline.loadTracks(withMediaType: .audio)
    let reader = try AVAssetReader(asset: timeline)
    let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false
    ])
    output.audioMix = mix
    reader.add(output)
    precondition(reader.startReading())
    var samples: [Int16] = []
    while let sample = output.copyNextSampleBuffer() {
        guard let block = sample.dataBuffer else { continue }
        var data = [Int16](repeating: 0, count: sample.numSamples)
        let status = data.withUnsafeMutableBytes { buffer in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: buffer.count, destination: buffer.baseAddress!)
        }
        precondition(status == noErr)
        samples.append(contentsOf: data)
    }
    precondition(reader.status == .completed)
    return samples
}

@MainActor
func dualTrackPlayback() async throws {
    let db = try sandbox()
    defer { try? FileManager.default.removeItem(at: db.root) }
    let meeting = Meeting(duration: 3, finished: true)
    try db.save(meeting)
    let folder = db.folder(meeting.id)
    let writer = SegmentWriter(folder: folder) { _ in }
    // In-phase speakers would saturate a direct sum for over half of each cycle.
    let mic = (0..<16000).map { Int16(sin(Double($0) * .pi / 16) * 26000) }
    let system = (0..<16000).map { Int16(sin(Double($0) * .pi / 16) * 22000) }
    for second in 0..<3 {
        try writer.append(mic, to: .mic, at: Double(second))
        if second != 1 { try writer.append(system, to: .system, at: Double(second)) }
    }
    try writer.flushAll()
    try await syntheticMovie(folder.appending(path: "screen-1000.mp4"), width: 320, height: 180)
    let store = Store(library: db)
    store.player.isMuted = true
    store.solo = .system
    store.scrub(to: 1.5)
    for _ in 0..<300 where store.loading { try await Task.sleep(for: .milliseconds(10)) }
    precondition(store.dualAudio && store.hasVideo && store.error.isEmpty, store.error)
    let item = store.player.currentItem!
    for source: Track? in [.system, .mic, nil] {
        store.solo = source
        let pcm = try await mixedPCM(item.asset, mix: item.audioMix)
        precondition(pcm.count == 48000)
        for (n, value) in pcm.enumerated() {
            let local = Int(mic[n % 16000])
            let remote = n / 16000 == 1 ? 0 : Int(system[n % 16000])
            let expected = source == .mic ? local : source == .system ? remote : (local + remote) / 2
            precondition(abs(Int(value) - expected) <= 1, "sample \(n) expected \(expected) got \(value)")
        }
        precondition(item === store.player.currentItem && abs(store.player.currentTime().seconds - 1.5) < 0.01)
    }
    store.play()
    for _ in 0..<200 where store.loading { try await Task.sleep(for: .milliseconds(10)) }
    store.solo = .mic
    precondition(store.playing && store.player.rate > 0 && store.player.currentItem === item)
    store.play()
    print("PASS solo mic, solo system and unclipped mix on the same paused and running AVPlayer item")

    let clips = try db.clips(meeting.id)
    let single = try await Playback.mix(clips.filter { $0.track == .mic })
    precondition(!single.dualAudio && single.audioMix() == nil)
    let encoder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["LAME"]!)
    for ext in ["mp3", "m4a", "mp4"] {
        let output = db.root.appending(path: "mix." + ext)
        if ext == "mp3" { try await Playback.export(clips, to: output, encoder: encoder) }
        else { try await db.export(meeting, to: output) }
        let pcm = try await mixedPCM(AVURLAsset(url: output))
        for second in 0..<3 {
            let from = second * 16000 + 5000
            let peak = pcm[from..<(from + 6000)].max()!
            let expected = second == 1 ? 13000 : 24000
            precondition(abs(Int(peak) - expected) < expected / 8, "\(ext) second \(second) peak \(peak)")
        }
    }
    store.selected = nil
    precondition(store.solo == nil && !store.dualAudio)
    print("PASS mixed MP3, M4A and MP4 levels independent of solo playback and track gap")
}

func cancelStalledEncoder() async throws {
    let db = try sandbox()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: db.root) }
    let clip = Clip(folder: db.root, track: .mic, time: 0)
    try AudioChunk.wav(Array(repeating: 16000, count: 96000)).write(to: clip.url)
    let original = Data("original".utf8)
    for phase in ["write", "flush"] {
        let folder = db.root.appending(path: phase)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let url = folder.appending(path: "meeting.mp3")
        try original.write(to: url)
        let export = Task {
            try await Playback.export([clip], to: url, encoder: Bundle.main.executableURL!)
        }
        // The mock writes a partial file either before reading PCM or after EOF.
        for _ in 0..<200 {
            if try fm.contentsOfDirectory(atPath: folder.path).count == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let pending = try fm.contentsOfDirectory(atPath: folder.path)
        precondition(pending.count == 2)
        let start = ContinuousClock.now
        export.cancel()
        do {
            try await export.value
            preconditionFailure("stalled encoder replaced prior export")
        } catch is CancellationError {}
        precondition(start.duration(to: .now) < .seconds(2))
        let files = try fm.contentsOfDirectory(atPath: folder.path)
        let saved = try Data(contentsOf: url)
        precondition(files == ["meeting.mp3"] && saved == original)
    }
    print("PASS cancellation unblocks stalled MP3 writes and flushes without replacing prior files")
}

func batchedAudioChecks() async throws {
    let db = try sandbox()
    defer { try? FileManager.default.removeItem(at: db.root) }
    let meeting = Meeting(duration: 7, finished: true)
    try db.save(meeting)
    let folder = db.folder(meeting.id)
    var clips: [Clip] = []
    var expected: [Int16] = []
    for i in 0..<70 {
        let time = Double(i) / 10
        let mic = Int16(1000 + 20 * i)
        let system = Int16(100 + 6 * i)
        let damaged = i == 31 || i == 32 || i == 64
        for track in Track.allCases {
            if track == .mic && i == 63 { continue }
            let clip = Clip(folder: folder, track: track, time: time)
            let wave = AudioChunk.wav(Array(repeating: track == .mic ? mic : system, count: 1600))
            try (track == .system && damaged ? Data("bad".utf8) : wave).write(to: clip.url)
            clips.append(clip)
        }
        let amplitude = ((i == 63 ? 0 : mic) + (damaged ? 0 : system)) / 2
        expected += Array(repeating: amplitude, count: 1600)
    }
    let playback = try await Playback.mix(clips.reversed(), duration: meeting.duration)
    let actual = try await mixedPCM(playback.asset, mix: playback.audioMix())
    precondition(playback.skipped == 3 && actual.count == expected.count)
    for i in expected.indices {
        precondition(abs(Int(actual[i]) - Int(expected[i])) <= 1, "batch boundary at sample \(i)")
    }
    print("PASS 139 out-of-order WAVs, three damaged segments and a gap across batch boundaries")
}

func truncatedWAVChecks() async throws {
    let db = try sandbox()
    defer { try? FileManager.default.removeItem(at: db.root) }
    let meeting = Meeting()
    try db.save(meeting)
    let folder = db.folder(meeting.id)
    let good = Clip(folder: folder, track: .mic, time: 0)
    let bad = Clip(folder: folder, track: .system, time: 2)
    let audio = AudioChunk.wav(Array(repeating: 2048, count: 16000))
    try audio.write(to: good.url)
    let destination = db.root.appending(path: "saved.m4a")
    let previous = Data("original".utf8)
    try previous.write(to: destination)
    for removed in [1, 16000] {
        // The header still declares a full second. AVFoundation accepts a shortened payload.
        try audio.dropLast(removed).write(to: bad.url)
        let mix = try await Playback.mix([good, bad])
        precondition(mix.skipped == 1 && !mix.dualAudio, "truncated payload accepted")
        do {
            _ = try bad.read()
            preconditionFailure("Whisper accepted a truncated WAV")
        } catch RecognitionError.unreadableClip {}
        do {
            try await db.export(meeting, to: destination)
            preconditionFailure("export overwrote the original with a shortened recording")
        } catch RecordingError.incompleteExport {}
        let saved = try Data(contentsOf: destination)
        let restored = try db.load()
        precondition(saved == previous && restored.first?.duration == 1)
    }
    print("PASS truncated PCM with intact header skipped in recovery, playback, local speech and strict export")
}
