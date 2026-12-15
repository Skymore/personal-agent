import Foundation
import os

// Run the test process itself as the worker. No credentials or service calls are involved.
func syntheticCloudWorker() {
    let args = Array(CommandLine.arguments.dropFirst())
    // A rejected local profile can fail before any of a long transcript is read.
    if args.first == "-region", args[3] == "8" { exit(8) }
    if args.last == "converse", let model = args.dropLast().last, model.hasPrefix("slow:") {
        if args.contains("-session") { _ = readLine() }
        else { _ = FileHandle.standardInput.readDataToEndOfFile() }
        let marker = String(model.dropFirst(5))
        precondition(FileManager.default.createFile(atPath: marker, contents: nil))
        sleep(10)
        print("迟到的回复")
        return
    }
    if args.contains("-session") {
        let openAI = args.last == "openai"
        var count = 0
        while let line = readLine() {
            let data = Data(line.utf8)
            let prompt: String
            if openAI {
                let request = try! JSONDecoder().decode([String: String].self, from: data)
                precondition(request["key"] == "synthetic-token")
                prompt = request["prompt"]!
            } else {
                prompt = try! JSONDecoder().decode(String.self, from: data)
            }
            count += 1
            if prompt.hasSuffix("stall") { sleep(8); return }
            let reply: [String: Any] = prompt.hasSuffix("limit") ? ["status": 6]
                : ["status": 0, "text": "\(count)\n" + prompt.components(separatedBy: "\n").dropFirst().joined(separator: "\n")]
            let bytes = try! JSONSerialization.data(withJSONObject: reply)
            FileHandle.standardOutput.write(bytes + Data([10]))
        }
        return
    }
    if args.first == "-region", args[3] == "recover" {
        let first = FileHandle.standardInput.readData(ofLength: 2)
        if first == Data([0, 4]) { exit(7) }
        let tail = FileHandle.standardInput.readDataToEndOfFile()
        precondition(first == Data([0, 16]) && tail.count == 1598)
        print(#"{"start":0,"end":0.05,"text":"已恢复","final":true}"#)
        return
    }
    if args.last == "transcribe", args[3] == "test profile" {
        var pcm = Data()
        while pcm.count < 3200 {
            let packet = FileHandle.standardInput.readData(ofLength: 3200 - pcm.count)
            precondition(!packet.isEmpty)
            pcm.append(packet)
        }
        precondition(pcm[0] == 0 && pcm[1] == 16)
        print(#"{"start":0,"end":0.05,"text":"draft","final":false}"#)
        fflush(stdout)
    }
    let data = FileHandle.standardInput.readDataToEndOfFile()
    if args.first == "-region", let code = Int32(args[3]) { exit(code) }
    if args.last == "assemblyai" {
        precondition(args == ["-language", "zh-CN", "-speakers", "assemblyai"] ||
                     args == ["-language", "zh-CN", "assemblyai"])
        let prefix = Data("synthetic-assembly\n".utf8)
        precondition(data.starts(with: prefix))
        let samples = data.dropFirst(prefix.count)
        precondition(samples.count == 1600 && samples[samples.startIndex + 1] == 16)
        if !args.contains("-speakers") { exit(5) }
        print(#"{"start":0,"end":0.04,"text":"临时","final":false}"#)
        print(#"{"start":0,"end":0.05,"text":"定稿","speaker":"A","final":true}"#)
        return
    }
    if args.last == "openai" {
        precondition(args == ["-model", "mock-openai", "openai"])
        let input = try! JSONDecoder().decode([String: String].self, from: data)
        precondition(input["key"] == "synthetic-token")
        switch input["prompt"] {
        case "auth": exit(5)
        case "limit": exit(6)
        case "timeout": exit(7)
        case "项目 A\n会议原文": print("模拟回复")
        default: preconditionFailure("unexpected input")
        }
        return
    }
    precondition(args.prefix(4) == ["-region", "unit", "-profile", "test profile"])
    if args.last == "converse" {
        if args[5] == "english" {
            let prompt = String(decoding: data, as: UTF8.self)
            precondition(prompt.contains("Write English meeting minutes") && prompt.contains("[00:00:00] System 合成内容"))
            print("Review\nUnassigned\nDecision [00:00:00]")
            return
        }
        if args[5] == "limit" || args[5] == "filtered" {
            print("临时标题\n临时项目\n不完整内容")
            exit(args[5] == "limit" ? 3 : 4)
        }
        precondition(args.suffix(3) == ["-model", "mock", "converse"])
        precondition(String(decoding: data, as: UTF8.self) == "会议内容")
        print("模拟结果")
        return
    }
    precondition(args.suffix(4) == ["-language", "zh-CN", "-speakers", "transcribe"])
    precondition(data.isEmpty)
    print(#"{"start":0,"end":0.05,"text":"系统声音","speaker":"0","final":true}"#)
    print(#"{"start":0.05,"end":0.1,"text":"回复","speaker":"1","final":true}"#)
    print(#"{"start":0.1,"end":0.1,"text":"abandoned","final":false}"#)
}

private func slowCloudChecks(_ options: CloudOptions) async throws {
    let db = try sandbox()
    defer { try? FileManager.default.removeItem(at: db.root) }
    let markers = (0..<8).map { db.root.appending(path: "ready-\($0)") }
    let start = ContinuousClock.now
    let tasks = markers.enumerated().map { index, marker in
        Task.detached(priority: .utility) {
            var config = options
            config.model = "slow:" + marker.path
            if index.isMultiple(of: 2) {
                return try await TranslationSession().translate("测试字幕", options: config)
            }
            return try await config.converse("会议内容")
        }
    }
    while !markers.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) {
        precondition(start.duration(to: .now) < .seconds(4), "workers did not start together")
        try await Task.sleep(for: .milliseconds(10))
    }
    let scheduled = await Task.detached(priority: .utility) { ContinuousClock.now }.value
    for task in tasks { task.cancel() }
    for task in tasks {
        do { _ = try await task.value; preconditionFailure("expected cancellation") }
        catch is CancellationError {}
    }
    precondition(start.duration(to: scheduled) < .seconds(4) && scheduled.duration(to: .now) < .seconds(2))
    print("PASS Swift background tasks run while eight translation and summary workers wait for replies")
}

func cloudPipelineChecks() async throws {
    let options = CloudOptions(executable: Bundle.main.executableURL!, region: "unit", profile: "test profile",
                               model: "mock", language: "zh", speechProvider: .transcribe, provider: .bedrock)
    try await slowCloudChecks(options)
    var invalid = options
    invalid.profile = "8"
    let restarted = TranslationSession()
    do {
        _ = try await restarted.translate(String(repeating: "会议", count: 100_000), options: invalid)
        preconditionFailure("ignored invalid profile")
    } catch CloudError.awsConfig {}
    let recovered = try await restarted.translate("恢复", options: options)
    precondition(recovered == "1\n恢复")
    for provider in [TextProvider.bedrock, .openAI] {
        var config = options
        config.provider = provider
        config.openAIModel = "mock"
        config.readKey = { _ in "synthetic-token" }
        let session = TranslationSession()
        let first = try await session.translate("first\n原文", options: config)
        precondition(first == "1\nfirst\n原文")
        do {
            _ = try await session.translate("limit", options: config)
            preconditionFailure("expected quota failure")
        } catch let error as CloudError {
            let expected: CloudError = provider == .openAI ? .openAILimit : .bedrockLimit
            precondition(error.localizedDescription == expected.localizedDescription)
        }
        let long = String(repeating: "会议", count: 20000)
        let third = try await session.translate(long, options: config)
        precondition(third == "3\n" + long)
        let stalled = Task { try await session.translate("stall", options: config) }
        try await Task.sleep(for: .milliseconds(100))
        let start = ContinuousClock.now
        stalled.cancel()
        do { _ = try await stalled.value; preconditionFailure("expected cancellation") }
        catch is CancellationError {}
        precondition(start.duration(to: .now) < .seconds(2))
    }
    print("PASS reusable per-track translation pipes, multiline replies, quota recovery and cancellation")
    let replies = OSAllocatedUnfairLock(initialState: [(Cue, Bool)]())
    let stream = SpeechStream(.system, config: options) { result, final, start in
        precondition([1, 4, 4.1].contains(start))
        if case .failure(let error) = result { preconditionFailure(error.localizedDescription) }
        replies.withLock { $0.append((try! result.get(), final)) }
    }
    let pcm = Array(repeating: Int16(4096), count: 800)
    for time in [1.0, 4.0, 4.1] {
        if time == 4.1 { stream.close() }
        stream.append(pcm, at: time)
        stream.append(pcm, at: time + 0.05)
        if time == 1 {
            for _ in 0..<500 {
                if replies.withLock({ !$0.isEmpty }) { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            precondition(replies.withLock { $0.count == 1 && $0[0].0.text == "draft" && !$0[0].1 })
            print("PASS cloud preview delivered while audio input is still open")
        }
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
    for _ in 0..<12 {
        async let mic = options.converse("会议内容")
        async let system = options.converse("会议内容")
        let pair = try await (mic, system)
        precondition(pair.0 == "模拟结果" && pair.1 == "模拟结果")
    }
    print("PASS offline AWS worker pipes, PCM, gaps, resume, partial IDs and Converse")
    for (profile, modelError, speechError) in [("5", CloudError.awsAuth, CloudError.awsAuth),
                                               ("6", .bedrockLimit, .speechLimit(.transcribe)),
                                               ("7", .bedrockTimeout, .speechTimeout(.transcribe)),
                                               ("8", .awsConfig, .awsConfig)] {
        var rejected = options
        rejected.profile = profile
        do {
            let text = profile == "8" ? String(repeating: "会议内容", count: 100_000) : "会议内容"
            _ = try await rejected.converse(text)
            preconditionFailure("ignored AWS failure")
        } catch { precondition(error.localizedDescription == modelError.localizedDescription, error.localizedDescription) }
        let failures = OSAllocatedUnfairLock(initialState: [String]())
        let track = SpeechStream(.system, config: rejected) { result, _, _ in
            if case .failure(let error) = result { failures.withLock { $0.append(error.localizedDescription) } }
        }
        track.append(pcm, at: 0)
        track.close()
        await track.drain()
        precondition(failures.withLock { $0 } == [speechError.localizedDescription])
    }
    print("PASS AWS authentication, service limits and timeouts on speech and text pipes")
    var reconnect = options
    reconnect.profile = "recover"
    let resumed = OSAllocatedUnfairLock(initialState: [String]())
    let interrupted = SpeechStream(.system, config: reconnect) { result, final, start in
        switch result {
        case .failure(let error):
            precondition(start == 0 && error.localizedDescription.contains("超时"))
            resumed.withLock { $0.append("timeout") }
        case .success(let cue):
            precondition(final && start == 0.1 && cue.time == 0.1 && cue.track == .system)
            resumed.withLock { $0.append(cue.text) }
        }
    }
    interrupted.append(Array(repeating: Int16(1024), count: 800), at: 0)
    await interrupted.drain()
    interrupted.append(pcm, at: 0.05) // The first child has closed its input.
    interrupted.reconnect()
    interrupted.append(pcm, at: 0.1)
    interrupted.close()
    await interrupted.drain()
    precondition(resumed.withLock { $0 } == ["timeout", "已恢复"])
    print("PASS manual Transcribe reconnect after a broken pipe starts at fresh audio without replay")

    var assembly = options
    assembly.speechProvider = .assemblyAI
    assembly.readKey = { precondition($0 == .assemblyAI); return "synthetic-assembly" }
    let received = OSAllocatedUnfairLock(initialState: [(Cue, Bool)]())
    let system = SpeechStream(.system, config: assembly) { result, final, start in
        precondition(start == 4.25)
        received.withLock { $0.append((try! result.get(), final)) }
    }
    system.append(pcm, at: 4.25)
    system.close()
    await system.drain()
    let rows = received.withLock { $0 }
    precondition(rows.count == 2 && !rows[0].1 && rows[1].1 && rows[0].0.id == rows[1].0.id)
    precondition(rows[1].0.speaker == "A" && rows[1].0.time == 4.25 && rows[1].0.text == "定稿")
    for expected in [CloudError.assemblyAuth, .missingKey(.assemblyAI)] {
        let failures = OSAllocatedUnfairLock(initialState: [String]())
        let mic = SpeechStream(.mic, config: assembly) { result, _, _ in
            if case .failure(let error) = result { failures.withLock { $0.append(error.localizedDescription) } }
        }
        mic.append(pcm, at: 0)
        mic.close()
        await mic.drain()
        precondition(failures.withLock { $0 } == [expected.localizedDescription])
        assembly.readKey = { throw CloudError.missingKey($0) }
    }
    let reads = OSAllocatedUnfairLock(initialState: 0)
    assembly.readKey = { key in
        let attempt = reads.withLock { $0 += 1; return $0 }
        if attempt == 1 { throw CloudError.missingKey(key) }
        return "synthetic-assembly"
    }
    let retry = SpeechStream(.system, config: assembly) { result, final, start in
        if start == 1 {
            guard case .failure = result else { preconditionFailure("expected missing key") }
        } else {
            precondition(start == 2)
            received.withLock { $0.append((try! result.get(), final)) }
        }
    }
    retry.append(pcm, at: 1)
    retry.append(pcm, at: 1.05)
    await retry.drain()
    precondition(reads.withLock { $0 } == 1)
    retry.reconnect()
    retry.append(pcm, at: 2)
    retry.close()
    await retry.drain()
    precondition(reads.withLock { $0 } == 2 && received.withLock { $0 }.last?.0.time == 2)
    print("PASS manual AssemblyAI reconnect reads the updated key only on new input")
    print("PASS AssemblyAI dual-track arguments, key isolation, PCM alignment, captions and authorization errors")
    var alternate = options
    alternate.provider = .openAI
    alternate.openAIModel = "mock-openai"
    alternate.readKey = { throw CloudError.missingKey($0) }
    do {
        _ = try await alternate.converse("项目 A\n会议原文")
        preconditionFailure("missing OpenAI key was ignored")
    } catch CloudError.missingKey(.openAI) {}
    alternate.readKey = { precondition($0 == .openAI); return "synthetic-token" }
    let reply = try await alternate.converse("项目 A\n会议原文")
    precondition(reply == "模拟回复")
    for (prompt, expected) in [("auth", CloudError.openAIAuth), ("limit", .openAILimit), ("timeout", .openAITimeout)] {
        do {
            _ = try await alternate.converse(prompt)
            preconditionFailure("OpenAI worker error was ignored")
        } catch { precondition(error.localizedDescription == expected.localizedDescription) }
    }
    print("PASS opt-in OpenAI model, pipe-only token, missing key, authorization and quota errors")
}

@MainActor
func translationQueueChecks() async {
    var active = Set<Track>()
    var finished: [Track: [String]] = [:]
    var peak = 0
    let queue = CaptionTranslations { cue, _ in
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
    let cancelled = CaptionTranslations { _, _ in preconditionFailure("cancelled work started") }
    cancelled.submit(Cue(id: "queued", time: 0, end: 1, track: .mic, text: "取消"))
    cancelled.cancel()
    await cancelled.drain()
    print("PASS ordered dual-track translation, cancellation and note exclusion")
}

@MainActor
func incompleteMinutesChecks() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let db = Library(root: root)
    let record = Meeting(title: "原有标题", project: "原有项目", finished: true, summary: "原有纪要")
    try db.save(record)
    try db.catalog.save(Cue(id: "1", time: 0, end: 1, track: .system, text: "合成内容"), in: record.id)
    let store = Store(library: db)
    for (model, expected) in [("limit", CloudError.truncated), ("filtered", .noAnswer)] {
        let options = CloudOptions(executable: Bundle.main.executableURL!, region: "unit", profile: "test profile",
                                   model: model, language: "zh", provider: .bedrock)
        store.summarize(record.id, options: options)
        while store.summaryTasks[record.id] != nil { try await Task.sleep(for: .milliseconds(5)) }
        let saved = try db.load().first!
        precondition(saved.title == record.title && saved.project == record.project && saved.summary == record.summary)
        precondition(store.error == expected.localizedDescription, store.error)
    }
    let previousError = store.error
    store.summarize(record.id, options: CloudOptions(model: "", provider: .bedrock))
    let task = store.summaryTasks[record.id]!
    task.cancel()
    await task.value
    precondition(store.error == previousError && store.summaryTasks.isEmpty)
    print("PASS incomplete, filtered and cancelled Bedrock replies preserve existing SQLite minutes")

    Interface.shared.language = .english
    let englishDB = Library(root: root.appending(path: "english"))
    let second = Meeting(finished: true)
    try englishDB.save(second)
    try englishDB.catalog.save(Cue(id: "2", time: 0, end: 1, track: .system, text: "合成内容"), in: second.id)
    let english = Store(library: englishDB)
    let options = CloudOptions(executable: Bundle.main.executableURL!, region: "unit", profile: "test profile",
                               model: "english", provider: .bedrock)
    english.summarize(second.id, options: options)
    await english.summaryTasks[second.id]?.value
    let result = try englishDB.load().first { $0.id == second.id }!
    precondition(result.project.isEmpty && result.summary == "Decision [00:00:00]")
    precondition(Recall.prompt(question: "Why?", sources: []).contains("Answer in English"))
    Interface.shared.language = .chinese
    print("PASS English prompts and unassigned project preserve original speech")

    let marker = root.appending(path: "worker-ready")
    let slow = CloudOptions(executable: Bundle.main.executableURL!, region: "unit", profile: "test profile",
                            model: "slow:" + marker.path, language: "zh", provider: .bedrock)
    store.summarize(record.id, options: slow)
    for _ in 0..<400 {
        if FileManager.default.fileExists(atPath: marker.path) { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    precondition(FileManager.default.fileExists(atPath: marker.path))
    let start = ContinuousClock.now
    await store.prepareForQuit()
    precondition(start.duration(to: .now) < .seconds(2))
    let saved = try db.load().first!
    precondition(store.summaryTasks.isEmpty && store.error == previousError && saved.summary == record.summary)
    print("PASS quitting stops a running Bedrock worker and preserves the prior minutes")
}

@MainActor
func captionOutageChecks() throws {
    let db = try sandbox()
    defer { try? FileManager.default.removeItem(at: db.root) }
    let meeting = Meeting()
    try db.save(meeting)
    let store = Store(library: db)
    store.startingID = meeting.id
    store.receive(.failure(CloudError.awsAuth), final: true, id: meeting.id, source: .system)
    store.receive(.failure(CloudError.assemblyAuth), final: true, id: UUID(), source: .mic)
    precondition(store.captionWarning == nil && store.error.contains("AWS"))
    store.liveID = meeting.id
    store.startingID = nil
    precondition(store.captionWarning == "系统字幕异常")
    let mic = Cue(id: "mic", time: 1, end: 2, track: .mic, text: "我说的话")
    store.receive(.success(mic), final: false, id: meeting.id, source: .mic)
    precondition(store.captionWarning == "系统字幕异常" && store.latest.last == mic)
    precondition(store.error.contains("AWS") && !store.recordingStatus.contains("AWS"))
    var remote = Cue(id: "remote", time: 2, end: 3, track: .system, text: "")
    store.receive(.success(remote), final: true, id: meeting.id, source: .system)
    precondition(store.captionWarning != nil)
    store.receive(.failure(CloudError.assemblyAuth), final: true, id: UUID(), source: .mic)
    precondition(store.captionWarning == "系统字幕异常" && store.error.contains("AWS"))
    remote.text = "恢复"
    store.receive(.success(remote), final: false, id: meeting.id, source: .system)
    precondition(store.captionWarning == nil && store.latest.last == remote)
    store.receive(.failure(CloudError.backlog), final: true, id: meeting.id, source: .system, streamStart: 5)
    precondition(store.previews[remote.id] == nil && store.previews[mic.id] == mic)
    store.receive(.success(remote), final: false, id: meeting.id, source: .system, streamStart: 1)
    precondition(store.previews[remote.id] == nil)
    store.receive(.success(remote), final: true, id: meeting.id, source: .system, streamStart: 1)
    let saved = try db.catalog.cue(remote.id, in: meeting.id)
    precondition(saved == remote && store.captionWarning == "系统字幕异常")
    precondition(store.reconnectableTracks == [.system])
    store.reconnectCaptions()
    precondition(store.reconnectableTracks.isEmpty && store.captionWarning == "字幕重连中" && store.error.isEmpty)
    store.receive(.failure(CloudError.awsAuth), final: true, id: meeting.id, source: .system, streamStart: 5)
    precondition(store.captionWarning == "字幕重连中" && store.previews[mic.id] == mic)
    store.receive(.failure(CloudError.speechTimeout(.transcribe)), final: true, id: meeting.id,
                  source: .system, streamStart: 6)
    precondition(store.reconnectableTracks == [.system] && store.captionWarning == "系统字幕异常")
    store.reconnectCaptions()
    let resumed = Cue(id: "new", time: 8, end: 9, track: .system, text: "继续")
    store.receive(.success(resumed), final: false, id: meeting.id, source: .system, streamStart: 8)
    store.receive(.failure(CloudError.awsAuth), final: true, id: meeting.id, source: .system, streamStart: 1)
    precondition(store.captionWarning == nil && store.latest.last == resumed && !store.error.contains("AWS"))
    print("PASS late cloud finals reach SQLite without changing the resumed stream status")
    store.receive(.failure(RecognitionError.failed), final: true, id: meeting.id, source: nil)
    precondition(store.captionWarning == "字幕异常" && store.reconnectableTracks.isEmpty)
    store.liveID = nil
    precondition(store.captionWarning == nil)
    print("PASS per-track caption outage, private error details, stale callbacks and resumed speech")
}

@MainActor
func overlappingCaptionChecks() throws {
    let db = try sandbox()
    defer { try? FileManager.default.removeItem(at: db.root) }
    let meeting = Meeting()
    try db.save(meeting)
    let store = Store(library: db)
    store.liveID = meeting.id
    var long = Cue(id: "remote", time: 0, end: 5.5, track: .system, text: "长句")
    var first = Cue(id: "first", time: 1, end: 2, track: .mic, text: "回应")
    let second = Cue(id: "second", time: 3, end: 4, track: .mic, text: "收到")
    func send(_ cue: Cue, final: Bool = true) {
        store.receive(.success(cue), final: final, id: meeting.id, source: cue.track)
    }
    send(first)
    send(second)
    send(long, final: false)
    precondition(store.latest.suffix(2) == [second, long], "ongoing speech was displaced by shorter replies")
    send(long)
    precondition(store.latest == [second, long] && store.previews.isEmpty)
    precondition(store.current?.cues == [long, first, second])
    first.translation = "Reply"
    send(first)
    send(Cue(id: "note", time: 6, end: 6, track: nil, text: "private"))
    precondition(store.latest == [second, long])
    long.translation = "Long speech"
    send(long)
    precondition(store.latest == [second, long])
    store.liveID = nil
    precondition(store.latest.isEmpty)
    print("PASS overlapping live previews, finals and delayed translations preserve transcript order")
}
