import Foundation
import Combine

func packetTimingChecks() throws {
    let db = try sandbox()
    defer { try? FileManager.default.removeItem(at: db.root) }
    let record = Meeting()
    try db.save(record)
    var finals: [AudioChunk] = []
    let writer = SegmentWriter(folder: db.folder(record.id)) { if $0.final { finals.append($0) } }
    var sent: [Int16] = []
    // Keep every marker above the speech threshold so the automatic cut stays at six seconds.
    for tick in 0..<650 {
        let time = Double(tick) / 100
        let input = Array(repeating: Int16(tick + 1001), count: 160)
        try writer.append(input, to: .mic, at: time)
        // Missing packets include the exact boundary between automatic WAV segments.
        if (30..<38).contains(tick % 100) || (600..<608).contains(tick) { continue }
        let delta = tick == 15 ? 0.000125 : 0
        let packet = try writer.append(input, to: .system, at: time + delta)!
        precondition(packet.time == Double(sent.count) / 16000)
        sent.append(contentsOf: packet.samples)
        if tick == 240 {
            let duplicate = try writer.append(input, to: .system, at: time)
            precondition(duplicate == nil)
        }
    }
    // Overlap the last 30 ms. Only the remaining 20 ms belong to this clip.
    let next = try writer.append(Array(repeating: -1, count: 480) + Array(repeating: 123, count: 320),
                                 to: .system, at: 6.47)!
    precondition(next.time == 6.5 && next.samples == Array(repeating: 123, count: 320))
    sent += next.samples
    let longGap = try writer.append([456], to: .system, at: 7)!
    precondition(longGap.time == 7 && longGap.samples == [456])
    try writer.flush(.system)
    let resumed = try writer.append([789], to: .system, at: 7.1)!
    precondition(resumed.time == 7.1 && resumed.samples == [789])
    try writer.flushAll()

    let system = finals.filter { $0.clip.track == .system }
    let mic = finals.filter { $0.clip.track == .mic }
    precondition(system.map { $0.clip.time } == [0, 6, 7, 7.1] && mic.count == 2)
    let playback = try system.prefix(2).flatMap { try $0.clip.read().samples }
    precondition(playback == sent && playback.count == 104320)
    let voice = try mic.flatMap { try $0.clip.read().samples }
    for tick in 0..<650 {
        let range = (tick * 160)..<((tick + 1) * 160)
        let missing = (30..<38).contains(tick % 100) || (600..<608).contains(tick)
        precondition(playback[range].allSatisfy { $0 == (missing ? 0 : Int16(tick + 1001)) })
        precondition(voice[range].allSatisfy { $0 == Int16(tick + 1001) })
    }
    print("PASS short dropouts, packet overlap, jitter, WAV boundary and matching Transcribe PCM")
}

func idlePacketChecks() throws {
    let db = try sandbox()
    defer { try? FileManager.default.removeItem(at: db.root) }
    let meeting = Meeting()
    try db.save(meeting)
    var closed: [Track] = []
    var finals: [AudioChunk] = []
    let writer = SegmentWriter(folder: db.folder(meeting.id)) { if $0.final { finals.append($0) } }
    func tick(_ time: Double) throws {
        for track in writer.idleTracks(at: time) {
            closed.append(track)
            try writer.flush(track)
        }
    }
    let packet = [Int16](repeating: 4096, count: 1600)
    try writer.append(packet, to: .system, at: 0)
    for i in 0..<60 {
        let time = Double(i) / 10
        try writer.append(packet, to: .mic, at: time)
        try tick(time)
        if i == 15 { precondition(finals.isEmpty && closed.isEmpty) }
        if i == 16 {
            precondition(closed == [.system] && finals.count == 1)
            let saved = try finals[0].clip.read()
            precondition(saved.samples == packet && saved.end == 0.1)
        }
        if i == 30 { try writer.append(packet, to: .system, at: time) }
    }
    precondition(closed == [.system, .system])
    precondition(finals.map { $0.clip.time } == [0, 3, 0] && finals.last?.end == 6)
    // A track ending exactly at a full segment still needs to close its cloud pipe once.
    try tick(7.5)
    try tick(10)
    try writer.flushAll()
    precondition(closed == [.system, .system, .mic] && finals.count == 3)
    print("PASS idle input finalizes short audio without a new packet and leaves the other track continuous")
}

func speechBoundaryChecks() throws {
    let db = try sandbox()
    defer { try? FileManager.default.removeItem(at: db.root) }
    let meeting = Meeting()
    try db.save(meeting)
    var finals: [AudioChunk] = []
    var drafts: [Track: [Int]] = [:]
    let writer = SegmentWriter(folder: db.folder(meeting.id)) { chunk in
        if chunk.final { finals.append(chunk) }
        else { drafts[chunk.clip.track, default: []].append(Int(chunk.clip.frame) + chunk.samples.count) }
    }
    var sent: [Int16] = []
    for i in 0..<130 {
        let time = Double(i) / 10
        // Five seconds of room tone, a short hesitation and a longer sentence break.
        let voiced = (50..<60).contains(i) || (65..<75).contains(i)
        let packet = [Int16](repeating: voiced ? -251 : 250, count: 1600)
        let cloud = try writer.append(packet, to: .system, at: time)!
        precondition(cloud.time == time && cloud.samples == packet)
        sent += packet
        try writer.append([Int16](repeating: 1024, count: 1600), to: .mic, at: time)
    }
    try writer.flushAll()
    let system = finals.filter { $0.clip.track == .system }
    let mic = finals.filter { $0.clip.track == .mic }
    precondition(system.map { $0.clip.time } == [0, 5, 8.1] && system.map(\.voiced) == [false, true, false])
    precondition(mic.map { $0.clip.time } == [0, 6, 12])
    precondition(drafts[.mic]?.prefix(4) == [6400, 11200, 16000, 20800])
    precondition(drafts[.mic]?.filter { $0 > 96000 }.first == 102400)
    precondition(drafts[.system] == [54, 57, 60, 68, 71, 74, 77].map { $0 * 1600 })
    print("PASS 400 ms first partial, 300 ms updates, no repeated silent previews or cross-track drift")
    let saved = try system.flatMap { try $0.clip.read().samples }
    precondition(saved == sent)
    print("PASS quiet lead-in, 500 ms hesitation, 600 ms phrase boundary and exact PCM on independent tracks")
}

@MainActor
func audioInterruptionChecks() async throws {
    let db = try sandbox()
    defer { try? FileManager.default.removeItem(at: db.root) }
    let store = Store(library: db)
    let first = UUID()
    store.startingID = first
    store.busy = true
    var stops = 0
    let observation = store.$busy.dropFirst().sink { if $0 { stops += 1 } }

    let interrupted = Task { await store.audioInterrupted(RecordingError.disconnected, in: first) }
    try await Task.sleep(for: .milliseconds(60))
    precondition(stops == 0)
    store.liveID = first
    store.startingID = nil
    store.busy = false
    await interrupted.value
    precondition(stops == 1 && store.error.contains(RecordingError.disconnected.localizedDescription))
    while store.busy { await Task.yield() }

    store.error = ""
    store.videoBusy = true
    let delayed = Task { await store.audioInterrupted(RecordingError.format, in: first) }
    try await Task.sleep(for: .milliseconds(60))
    store.liveID = UUID()
    store.videoBusy = false
    await delayed.value
    precondition(stops == 1 && store.error.isEmpty)
    observation.cancel()
    store.busy = true
    await store.audioInterrupted(RecordingError.format, in: store.liveID!)
    precondition(store.busy && store.error.isEmpty)
    print("PASS Mac audio interruption during startup stops once and late failures cannot stop the next meeting")
}
