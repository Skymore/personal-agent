import Foundation
import os

// Run the test process itself as the worker. No credentials or service calls are involved.
func syntheticCloudWorker() {
    let args = Array(CommandLine.arguments.dropFirst())
    precondition(args.prefix(4) == ["-region", "unit", "-profile", "test profile"])
    let data = FileHandle.standardInput.readDataToEndOfFile()
    if args.last == "converse" {
        precondition(args.suffix(3) == ["-model", "mock", "converse"])
        precondition(String(decoding: data, as: UTF8.self) == "会议内容")
        print("模拟结果")
        return
    }
    precondition(args.suffix(4) == ["-language", "zh-CN", "-speakers", "transcribe"])
    precondition(data.count == 3200 && data.first == 0 && data[1] == 16)
    print(#"{"start":0,"end":0.05,"text":"draft","final":false}"#)
    print(#"{"start":0,"end":0.05,"text":"系统声音","speaker":"0","final":true}"#)
    print(#"{"start":0.05,"end":0.1,"text":"回复","speaker":"1","final":true}"#)
    print(#"{"start":0.1,"end":0.1,"text":"abandoned","final":false}"#)
}

func cloudPipelineChecks() async throws {
    let options = CloudOptions(executable: Bundle.main.executableURL!, region: "unit", profile: "test profile",
                               model: "mock", language: "zh")
    let replies = OSAllocatedUnfairLock(initialState: [(Cue, Bool)]())
    let stream = SpeechStream(.system, config: options) { result, final in
        if case .failure(let error) = result { preconditionFailure(error.localizedDescription) }
        replies.withLock { $0.append((try! result.get(), final)) }
    }
    let pcm = Array(repeating: Int16(4096), count: 800)
    for time in [1.0, 4.0, 4.1] {
        if time == 4.1 { stream.close() }
        stream.append(pcm, at: time)
        stream.append(pcm, at: time + 0.05)
    }
    stream.close()
    await stream.drain()
    let results = replies.withLock { $0 }
    let cleared = results.filter { $0.1 && $0.0.text.isEmpty }.map { $0.0.id }
    precondition(cleared.count == 3)
    for id in cleared {
        precondition(results.contains { !$0.1 && $0.0.id == id && $0.0.text == "abandoned" })
    }
    let finals = results.filter { $0.1 && $0.0.speaker == "0" }.map { $0.0 }.sorted { $0.time < $1.time }
    precondition(results.count == 15 && finals.map(\.time) == [1, 4, 4.1])
    precondition(Set(finals.map(\.id)).count == 3)
    for cue in finals {
        precondition(results.contains { $0.1 && $0.0.speakerSession == cue.speakerSession && $0.0.speaker == "1"
            && $0.0.id != cue.id && $0.0.text == "回复" && $0.0.time == cue.end })
        precondition(cue.text == "系统声音" && cue.speaker == "0" && cue.track == .system)
        precondition(results.contains { !$0.1 && $0.0.id == cue.id && $0.0.text == "draft" })
    }
    let reply = try await options.converse("会议内容")
    precondition(reply == "模拟结果")
    print("PASS offline AWS worker pipes, PCM, gaps, resume, partial IDs and Converse")
}

@MainActor
func translationQueueChecks() async {
    var active = Set<Track>()
    var finished: [Track: [String]] = [:]
    var peak = 0
    let queue = CaptionTranslations { cue in
        let track = cue.track!
        precondition(active.insert(track).inserted)
        peak = max(peak, active.count)
        try? await Task.sleep(for: .milliseconds(2))
        finished[track, default: []].append(cue.id)
        active.remove(track)
    }
    let ids = (0..<20).map(String.init)
    for id in ids {
        for track in Track.allCases {
            queue.submit(Cue(id: id, time: 0, end: 1, track: track, text: "原文"))
        }
    }
    queue.submit(Cue(id: "note", time: 0, end: 0, track: nil, text: "重点"))
    await queue.drain()
    precondition(peak == 2 && finished[.mic] == ids && finished[.system] == ids)
    let cancelled = CaptionTranslations { _ in preconditionFailure("cancelled work started") }
    cancelled.submit(Cue(id: "queued", time: 0, end: 1, track: .mic, text: "取消"))
    cancelled.cancel()
    await cancelled.drain()
    print("PASS ordered dual-track translation, cancellation and note exclusion")
}
