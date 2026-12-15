import AVFoundation

// Feed only synthesized speech through the normal segment writer and local caption queue.
@MainActor
func realtimeCaptions(seconds: Int) async throws {
    precondition(seconds >= 6 && seconds.isMultiple(of: 6), "Use a positive multiple of six seconds")
    let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appending(path: ".build")
    let engine = Whisper(binary: dir.appending(path: "speech/agent-speech"), model: dir.appending(path: "ggml-tiny.bin"))
    precondition(engine.available, "Run scripts/build.sh before testing local captions")
    let db = try sandbox()
    defer { try? FileManager.default.removeItem(at: db.root) }
    let meeting = Meeting()
    try db.save(meeting)
    var packets: [Track: [[Int16]]] = [:]
    var onset: [Track: Double] = [:]
    for track in Track.allCases {
        let source = dir.appending(path: track == .mic ? "test-speech.wav" : "test-system.wav")
        var pcm = try speechSamples(source)
        onset[track] = Double(pcm.firstIndex(where: AudioChunk.audible)!) / 16000
        pcm += Array(repeating: 0, count: 96000 - pcm.count)
        packets[track] = stride(from: 0, to: pcm.count, by: 1600).map { Array(pcm[$0..<($0 + 1600)]) }
    }

    var submitted: [String: Double] = [:]
    var latencies: [Int] = []
    var firstPartial: [String: Int] = [:]
    var origin = 0.0
    var previews = 0
    var requested = 0
    let queue = CaptionQueue(whisper: engine) { result, final in
        DispatchQueue.main.async {
            let cue = try! result.get()
            guard final else {
                previews += 1
                if !cue.text.isEmpty, firstPartial[cue.id] == nil {
                    let speechStart = origin + (cue.time / 6).rounded() * 6 + onset[cue.track!]!
                    firstPartial[cue.id] = Int((CaptureClock.now - speechStart) * 1000)
                }
                return
            }
            let sent = submitted.removeValue(forKey: cue.id)!
            guard !cue.text.isEmpty else { return }
            try! db.catalog.save(cue, in: meeting.id)
            latencies.append(Int((CaptureClock.now - sent) * 1000))
        }
    }
    let writer = SegmentWriter(folder: db.folder(meeting.id)) { chunk in
        if chunk.final { submitted[chunk.clip.id] = CaptureClock.now }
        else { requested += 1 }
        queue.submit(chunk)
    }
    let clock = ContinuousClock()
    origin = CaptureClock.now
    let start = clock.now
    var maxDelay: Duration = .zero
    for tick in 0..<(seconds * 10) {
        let deadline = start + .milliseconds((tick + 1) * 100)
        try await clock.sleep(until: deadline)
        maxDelay = max(maxDelay, deadline.duration(to: clock.now))
        for track in Track.allCases {
            try writer.append(packets[track]![tick % 60], to: track, at: Double(tick) / 10)
        }
        if (tick + 1).isMultiple(of: 3000) {
            print("Elapsed \((tick + 1) / 10)s, \(latencies.count) spoken finals, \(submitted.count) pending, max tick delay \(maxDelay)")
        }
    }
    try writer.flushAll()
    await queue.drain()
    precondition(submitted.isEmpty)
    let cues = try db.catalog.cues(meeting.id)
    let clips = try db.clips(meeting.id)
    for track in Track.allCases {
        let rows = cues.filter { $0.track == track }
        precondition(rows.count == seconds / 6)
        for (index, cue) in rows.enumerated() {
            precondition(abs(cue.time - Double(index * 6)) < 0.1)
            precondition(cue.text.localizedCaseInsensitiveContains(track == .mic ? "meeting" : "budget"))
        }
        var frame = 0
        for clip in clips.filter({ $0.track == track }).sorted(by: { $0.time < $1.time }) {
            precondition(Int((clip.time * 16000).rounded()) == frame)
            frame += try clip.read().samples.count
        }
        precondition(frame == seconds * 16000)
    }
    let first = firstPartial.values.sorted()
    precondition(!first.isEmpty)
    print("Speech onset to first nonempty preview in ms: \(first.count)/\(cues.count) utterances, median \(first[first.count / 2]), p95 \(first[(first.count * 95 - 1) / 100]), max \(first.last!)")
    latencies.sort()
    print("PASS \(seconds)s paced synthetic captions, \(clips.count) WAV files, \(previews)/\(requested) previews, \(cues.count) spoken finals")
    print("Final submission to SQLite in ms: median \(latencies[latencies.count / 2]), p95 \(latencies[(latencies.count * 95 - 1) / 100]), max \(latencies.last!), max tick delay \(maxDelay)")
}
