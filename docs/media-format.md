# 本地记录与进程协议

## 时间轴

媒体与字幕位置从本次录音的起点算起，单位为秒。暂停时冻结时钟，恢复后扣除暂停长度。单轨静音、单独停止录屏保留真实空白时段。如果最后一段音频早于停止录制时刻，播放和导出会将余下时段填为静音，原始 WAV 保持不变。仅有已封装录屏的会议使用静音时间轴，支持回放和 MP4 导出。缺少全部音视频的记录只显示文字导出选项。日历匹配使用开始与结束的墙钟时间，包含暂停。

macOS 根据 ScreenCaptureKit 的 [synchronizationClock](https://developer.apple.com/documentation/screencapturekit/scstream/synchronizationclock) 将音频和画面的采样时间戳转换到同一台机器的 Core Media 主时钟。恢复录制或重新开麦时，丢弃起点早于恢复时刻的旧缓冲。音频和录屏使用同一暂停或结束时刻。

Windows 用 WASAPI 回调时的单调时钟和输入帧数估算缓冲起点。恢复或重新开麦时重建对应采样率转换器，丢弃估算起点早于恢复时刻的整个缓冲。写盘与云端识别使用同一批有效样本。

缺失的音频包会造成轨道错位。Mac 以 16 kHz 采样位置核对每个包，忽略不足 1 毫秒的抖动，短缺口填静音，已有采样重叠的部分丢弃。Windows 的回调时间可能波动，50 毫秒起的短缺口才填静音，回调靠得很近时仍保留全部样本。两端遇到超过 250 毫秒的缺口时都结束旧分段，在新的起点继续。传给所选语音服务的音频与写入 WAV 的内容共用校正后的采样位置。

每一轨单独在约 6 秒处分段。至少 2 秒的片段中，已出现声音后连续 600 毫秒没有采样绝对值超过 250 时，提前写盘。整段安静达到 2 秒后遇到有声包，先保存安静部分，以免新句子被切开。连续输入的切段不会断开云端连接，也不会删减 PCM。Whisper 接收完整片段，生成的字幕以第一个和最后一个超过阈值的采样为基准，前后各保留最多 100 毫秒。字幕 ID 仍使用原分段文件名。

每场会议使用独立的 UUID 目录。原始媒体文件名携带时间位置，异常退出时可以扫描已完成的文件。

| 文件 | 格式 | 起点 |
| --- | --- | --- |
| `mic-<frame>.wav` | 单声道 PCM S16LE，16 kHz | frame / 16000 |
| `system-<frame>.wav` | 单声道 PCM S16LE，16 kHz | frame / 16000 |
| `screen-<ms>.mp4` | H.264 无声视频 | ms / 1000 |

录屏编码过程中写入 `pending-<ms>.mp4`，完成封装后重命名为 `screen-<ms>.mp4`。播放与导出只使用已封装片段。打开未完成的记录时，会以最后一段已封装视频的起点加上片段时长，与两轨音频的末尾比较，取最晚的时间作为回放时长。

两端录制的 WAV 均为 44 字节文件头，后接 16 位 PCM。文件头声明的音频长度与实际数据不一致时，回放和字幕补全会跳过受损分段，导出会报错。

同轨按数值起点排序。混合回放按起点放置轨道，单独导出的音频只包含声音。

## SQLite

根目录的 `Meetings.sqlite` 采用 WAL。会议元数据与逐句数据分开写入，逐字稿按会议、起点排序。Swift Codable 的 Date 使用 2001-01-01 00:00:00 UTC 以来的秒数。字幕 ID 仅在单场会议内唯一。无 track 的 cue 表示笔记或重点标记。云端字幕使用 <识别流 UUID>-<序号> 作为 ID。speaker 是服务返回的编号，speakerName 是可选的人工姓名，编号仅在本次识别流内有效。全文检索通过触发器更新。日报按本地日期存储，每个项目引用来源会议 UUID。历史问答保存在 answers 表，payload 包含 id、created、question、text 和按序排列的 sources。每个来源用会议 UUID（meeting）和字幕 ID（cue）定位。删除来源会议时 SQLite 触发器会删除相关问答和引用它的日报。

## 本地识别

以参数 `<模型路径> <语言>` 启动 agent-speech，语言使用 auto、en 或 zh。每条输入由四字节小端无符号整数表示的字节长度和 PCM 内容组成，不含 WAV 头。每条输出为同样的长度前缀加 UTF-8 文字。请求和响应顺序一一对应。一个进程复用同一模型，单次请求不携带之前发言的上下文。关闭标准输入表示结束会话。

## 云服务辅助进程

Rust 程序 `agent-cloud` 访问 AWS 时，指定 Profile 使用该配置的凭据，留空使用 AWS SDK 默认凭据链，公共参数为 `-region <region> -profile <profile>`。所有选项放在子命令前。标准输入、输出通过进程管道传输。结束时关闭标准输入，继续读取直到标准输出结束。

- `-language <auto|en-US|zh-CN> [-speakers] transcribe` 每条音轨单独一个进程。auto 通过 [IdentifyMultipleLanguages](https://docs.aws.amazon.com/transcribe/latest/APIReference/API_streaming_StartStreamTranscription.html) 指定 en-US 和 zh-CN，固定语言仅设置 LanguageCode。连续输入单声道 PCM S16LE 16 kHz。输出为逐行 JSON，包含 start、end、text、final 和可选 speaker。时间是相对当前流的秒数，客户端加上流的起点。临时文字覆盖同一条正在识别的字幕，final 为真时定稿。依据 [Amazon Transcribe 流式 Item 字段](https://docs.aws.amazon.com/transcribe/latest/APIReference/API_streaming_Item.html)中的 speaker、起止时间与单词位置，遇到发言人变化时连续输出多条定稿。第一条沿用预览的 ID，后续条目在同一条流中递增。
- `-language <auto|en-US|zh-CN> [-speakers] assemblyai` 标准输入首行为 API 密钥，后接同样的 PCM。密钥放在 [WebSocket 请求头](https://www.assemblyai.com/docs/streaming/api-spec/streaming-websocket)中，使用 `assemblyai-stt-3-7-realtime` 模型。按[消息顺序](https://www.assemblyai.com/docs/streaming/message-sequence)等候 Begin，再发送 100 毫秒音频块，尾块不足 20 毫秒时补零。Turn 按单词毫秒时间转换为字幕秒数，同一 turn_order 只接受一次定稿。遇到 EOF 后发送 Terminate，读取尾句直到 Termination。输出与 transcribe 相同。
- `-model <模型 ID> converse` 输入一段 UTF-8 提示，关闭输入后读取完整的 UTF-8 回复。辅助进程检查 [Amazon Bedrock Converse 的 stopReason](https://docs.aws.amazon.com/bedrock/latest/APIReference/API_runtime_Converse.html)。仅接受 end_turn 或 stop_sequence 结束的非空文字。退出码 3 表示上下文或输出长度超限，4 表示模型未返回可用的完整内容。两种情况都不会写出部分结果。
- `-model <模型 ID> openai` 使用 [OpenAI Responses API](https://developers.openai.com/api/reference/resources/responses/methods/create/)。通过标准输入传递含 `key` 和 `prompt` 的 UTF-8 JSON。进程将密钥放入 Authorization 头，发送 `model`、`input` 和 `store: false`，忽略推理项，只提取已完成消息中的 `output_text`。遇到拒绝、未完成、空内容时不写出部分结果。退出码 3 和 4 与 Bedrock 一致，5 代表认证或权限错误，6 代表限流或配额不足。此模式不加载 AWS 配置。

字幕翻译在 `-model` 前增加 `-session`，每条音轨独立启动一个进程。同一音轨按顺序发送请求，收到一条回复后再发送下一条。输入输出均为 UTF-8，每行一个 JSON 值。Bedrock 输入为 JSON 字符串，OpenAI 输入为包含 `key` 和 `prompt` 的对象。正文中的换行需转义。成功返回 `{"status":0,"text":"…"}`，失败只返回包含同一组状态码的 `status`。单条失败不影响后续请求。初始化失败时进程以相应状态码退出。每次请求只包含当前句，不附加前文。音轨翻译结束时关闭输入，取消时终止进程。

AWS 和 AssemblyAI 请求遇到可识别的凭证或权限错误时返回 5，限流或配额不足返回 6，超时返回 7。两种语音服务的建连、单次发送和结束后等待定稿各有 15 秒期限，Bedrock 单次请求期限为 90 秒。AWS 本地配置加载失败或无法确定区域时返回 8。即使辅助程序在读完逐字稿前就已退出，应用也优先报告服务错误。应用根据退出码显示对应提示，辅助进程不会打印服务返回的错误正文。
