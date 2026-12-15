import Foundation

extension Process {
    // Observe exit even if the calling task is cancelled or resumes on a different thread.
    func runWithExitStatus() throws -> Task<Int32?, Never> {
        let (exits, signal) = AsyncStream<Int32>.makeStream()
        terminationHandler = { child in
            signal.yield(child.terminationStatus)
            signal.finish()
        }
        try run()
        return Task {
            var statuses = exits.makeAsyncIterator()
            return await statuses.next()
        }
    }
}

struct CloudOptions {
    var executable = Bundle.main.executableURL!.deletingLastPathComponent().appending(path: "agent-cloud")
    var region = UserDefaults.standard.string(forKey: "region") ?? "us-west-2"
    var profile = UserDefaults.standard.string(forKey: "profile") ?? ""
    var model = UserDefaults.standard.string(forKey: "model") ?? ""
    var language = UserDefaults.standard.string(forKey: "language") ?? "auto"
    var speech = UserDefaults.standard.bool(forKey: "awsSpeech")
    var speechProvider = SpeechProvider.selected
    var translate = UserDefaults.standard.bool(forKey: "translate")
    var summarize = UserDefaults.standard.bool(forKey: "summarize")
    var target = UserDefaults.standard.string(forKey: "target") ?? "简体中文"

    var provider = TextProvider.selected
    var openAIModel = UserDefaults.standard.string(forKey: "openAIModel") ?? ""
    var readKey: (ServiceKey) throws -> String = { try $0.read() }

    func process(_ args: [String]) -> Process {
        let process = Process()
        process.executableURL = executable
        let aws = args.last == "transcribe" || args.last == "converse"
        process.arguments = aws ? ["-region", region, "-profile", profile] + args : args
        process.standardError = FileHandle.nullDevice
        return process
    }

    func converse(_ prompt: String) async throws -> String {
        try Task.checkCancellation()
        let id = (provider == .openAI ? openAIModel : model).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { throw CloudError.model(provider) }
        let payload: Data
        switch provider {
        case .bedrock: payload = Data(prompt.utf8)
        case .openAI:
            payload = try JSONEncoder().encode(["key": readKey(.openAI), "prompt": prompt])
        }
        try Task.checkCancellation()
        let tool = process(["-model", id, provider == .openAI ? "openai" : "converse"])
        let input = Pipe(), output = Pipe()
        tool.standardInput = input
        tool.standardOutput = output
        let exit = try tool.runWithExitStatus()
        return try await withTaskCancellationHandler {
            let (response, status, sent) = await Task.detached(priority: .utility) {
                let sent = Result {
                    defer { try? input.fileHandleForWriting.close() }
                    try input.fileHandleForWriting.write(contentsOf: payload)
                }
                let response = output.fileHandleForReading.readDataToEndOfFile()
                return (response, await exit.value, sent)
            }.value
            try Task.checkCancellation()
            // A profile error can close stdin before a long transcript finishes writing.
            switch status {
            case 0: try sent.get()
            case 3: throw CloudError.truncated
            case 4: throw CloudError.noAnswer
            case 5: throw provider == .openAI ? CloudError.openAIAuth : CloudError.awsAuth
            case 6: throw provider == .openAI ? CloudError.openAILimit : CloudError.bedrockLimit
            case 7: throw CloudError.bedrockTimeout
            case 8: throw CloudError.awsConfig
            default: throw provider == .openAI ? CloudError.openAI : CloudError.bedrock
            }
            return String(decoding: response, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        } onCancel: {
            if tool.isRunning { tool.terminate() }
        }
    }
}

enum CloudError: LocalizedError {
    case speech(SpeechProvider), bedrock, model(TextProvider), backlog, truncated, noAnswer, awsConfig
    case awsAuth, bedrockLimit, bedrockTimeout, speechLimit(SpeechProvider), speechTimeout(SpeechProvider)
    case missingKey(ServiceKey), keychain(ServiceKey), assemblyAuth, openAI, openAIAuth, openAILimit
    var errorDescription: String? {
        switch self {
        case .backlog: return "云端识别积压，已停止发送此音轨。录音继续保存，可在会后用本地模型补全。"
        case .speech(let service): return "\(service.rawValue) 连接失败，请检查配置和网络。已采集的录音仍保存在本机。"
        case .awsConfig: return "无法加载 AWS 配置，请检查区域、Profile 名称和本机配置文件。"
        case .awsAuth: return "AWS 拒绝访问，请检查所选配置的凭证是否过期，以及服务权限。"
        case .bedrockLimit: return "已达到 Amazon Bedrock 用量或请求速率限制。"
        case .bedrockTimeout: return "Amazon Bedrock 请求超时，请检查网络。"
        case .speechLimit(let service): return "已达到 \(service.rawValue) 并发或用量限制。录音继续保存，可在会后用本地模型补全。"
        case .speechTimeout(let service): return "\(service.rawValue) 连接超时。录音继续保存，可在会后用本地模型补全。"
        case .bedrock: return "Bedrock 请求失败，请检查 AWS 配置及模型权限。"
        case .truncated: return "已达到模型的上下文或输出上限。本次结果未保存，请选择支持更长内容的模型。"
        case .noAnswer: return "模型未返回可用的完整文字。本次结果未保存。"
        case .model(let provider): return "请先设置 \(provider.rawValue) 模型 ID。"
        case .missingKey(let key): return "请先在「设置 → 云服务」中保存 \(key.rawValue) API 密钥。"
        case .keychain(let key): return "无法访问钥匙串中的 \(key.rawValue) 密钥，请检查钥匙串权限。"
        case .assemblyAuth: return "AssemblyAI 拒绝访问，请检查 API 密钥及账户状态。"
        case .openAI: return "OpenAI 请求失败，请检查模型 ID 和网络。"
        case .openAIAuth: return "OpenAI 拒绝访问，请检查 API 密钥和模型权限。"
        case .openAILimit: return "已达到 OpenAI 用量或请求速率限制。"
        }
    }
}

struct CloudCaption: Decodable {
    let start: Double
    let end: Double
    let text: String
    let speaker: String?
    let final: Bool
}

// One ordered pipe per track. A paused or muted source starts a new time base on resume.
final class SpeechStream {
    typealias Delivery = (Result<Cue, Error>, Bool, Double) -> Void
    private let queue = DispatchQueue(label: "agent.transcribe")
    private let config: CloudOptions
    private let deliver: Delivery
    private let track: Track
    // The capture queue owns the time base and never blocks on network writes.
    private let available = DispatchSemaphore(value: 250)
    private var expected = 0.0
    private var overloaded = false
    private var handle: FileHandle?
    private var failed = false
    private let readers = DispatchGroup()

    init(_ track: Track, config: CloudOptions, deliver: @escaping Delivery) {
        self.track = track
        self.config = config
        self.deliver = deliver
    }

    func append(_ samples: [Int16], at time: Double) {
        guard !overloaded, !samples.isEmpty else { return }
        guard available.wait(timeout: .now()) == .success else {
            overloaded = true
            close()
            deliver(.failure(CloudError.backlog), true, time)
            return
        }
        if time - expected > 0.25 { close() }
        expected = time + Double(samples.count) / 16000
        queue.async { [self] in
            defer { available.signal() }
            guard !failed else { return }
            do {
                if handle == nil { try open(offset: time) }
                try samples.withUnsafeBytes { try handle?.write(contentsOf: Data($0)) }
            } catch {
                failed = true
                // A broken pipe has a reader that will report the worker's specific error.
                if let handle { try? handle.close() }
                else { deliver(.failure(error as? CloudError ?? .speech(config.speechProvider)), true, time) }
            }
        }
    }

    private func open(offset: Double) throws {
        let language = ["en": "en-US", "zh": "zh-CN"][config.language] ?? "auto"
        let service = config.speechProvider
        let key = service == .assemblyAI ? try config.readKey(.assemblyAI) : nil
        let command = service == .assemblyAI ? "assemblyai" : "transcribe"
        let tool = config.process(["-language", language] + (track == .system ? ["-speakers"] : []) + [command])
        let input = Pipe(), output = Pipe()
        tool.standardInput = input
        tool.standardOutput = output
        let exit = try tool.runWithExitStatus()
        handle = input.fileHandleForWriting
        readers.enter()
        Task.detached { [self] in
            var preview: Cue?
            defer {
                // Closing an interrupted stream can leave its last partial without a final.
                if var pending = preview {
                    pending.text = ""
                    deliver(.success(pending), true, offset)
                }
                readers.leave()
            }
            let session = UUID().uuidString
            var index = 0
            do {
                for try await line in output.fileHandleForReading.bytes.lines {
                    let row = try JSONDecoder().decode(CloudCaption.self, from: Data(line.utf8))
                    let cue = Cue(id: session + "-\(index)", time: offset + row.start, end: offset + row.end,
                                  track: track, text: row.text, speaker: row.speaker)
                    preview = row.final ? nil : cue
                    deliver(.success(cue), row.final, offset)
                    if row.final { index += 1 }
                }
                switch await exit.value {
                case 0: break
                case 5: throw service == .assemblyAI ? CloudError.assemblyAuth : CloudError.awsAuth
                case 6: throw CloudError.speechLimit(service)
                case 7: throw CloudError.speechTimeout(service)
                case 8: throw CloudError.awsConfig
                default: throw CloudError.speech(service)
                }
            } catch { deliver(.failure(error as? CloudError ?? .speech(service)), true, offset) }
        }
        if let key { try handle?.write(contentsOf: Data((key + "\n").utf8)) }
    }

    // Only an explicit reconnect clears a failed write or an overloaded producer.
    func reconnect() {
        overloaded = false
        close()
        queue.async { [self] in failed = false }
    }

    func close() {
        queue.async { [self] in
            try? handle?.close()
            handle = nil
        }
    }

    func drain() async {
        await withCheckedContinuation { continuation in
            queue.async { [readers] in
                readers.notify(queue: .main) { continuation.resume() }
            }
        }
    }
}

// A slow translation should not launch an extra process for every incoming sentence.
@MainActor
final class CaptionTranslations {
    private var inputs: [Track: AsyncStream<Cue>.Continuation] = [:]
    private var workers: [Task<Void, Never>] = []

    init(translate: @escaping @MainActor (Cue) async -> Void) {
        for track in Track.allCases {
            let (stream, input) = AsyncStream<Cue>.makeStream()
            inputs[track] = input
            workers.append(Task {
                for await cue in stream {
                    guard !Task.isCancelled else { return }
                    await translate(cue)
                }
            })
        }
    }

    func submit(_ cue: Cue) {
        guard let track = cue.track else { return }
        inputs[track]?.yield(cue)
    }

    func cancel() {
        for worker in workers { worker.cancel() }
    }

    func drain() async {
        for input in inputs.values { input.finish() }
        for worker in workers { await worker.value }
    }
}
