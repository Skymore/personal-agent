# 开发验证清单

## 可重复的离线验证

运行 `scripts/build.sh` 和 `scripts/test.sh`。脚本在本机构建 App，并对临时目录中的合成媒体执行以下检查。

- 48 kHz 浮点单声道和立体声各一秒，通过实际采集转换函数输出 16,000 个有声采样。在同一实例切换 44.1、48 和 16 kHz 格式，前两种分别连续输入 500 个 512 帧缓冲区，要求输出总长度与理论值相差不超过两个采样。
- 用合成 Core Media 时间戳检查延迟到达、无效时间戳、暂停时钟冻结、恢复及重新开麦时丢弃旧缓冲。Windows 输入 48 kHz 双声道正负信号，检查跨越暂停和单独关麦边界的缓冲不会写入 WAV 或传入模拟云端，并核对接受的时间位置和每个采样。模拟单轨关闭再开启，在独立 WAV 分段中保留缺口。读取未结束会议时，找到已写入的尾段。
- 两端用合成输入检查两轨独立的峰值、静音、无数据超时、暂停和单独关麦清零。Mac 在内存中渲染不同状态，按亮起的像素验证六格电平与紧凑尺寸。
- Mac 在内存中渲染长句，逐一检查原文、译文与双语模式在 14、20、32 pt 下的文本颜色及尺寸。用合成显示器坐标检查负坐标、跨屏、外接显示器断开及可用面积缩小后的窗口定位。未采集屏幕。
- 在静音 AVPlayer 上用两场临时录音验证快速切换会议、连续点选多句时最终定位最后一句、取消加载。
- 双轨混合回放与 M4A 导出时长检查。合成三段 H.264 视频，检查每段的起点、导出 MP4 的媒体类型、总时长及黑帧。仅提供一帧合成画面并把时钟推进 74 秒，验证静态演示文稿可分成 30 秒、30 秒和 14 秒三段独立解码。
- 使用 10,000 条合成字幕检查临时字幕插入、播放定位、双人重叠说话和同一时间的译文更新顺序。Mac 在含 2,000 条字幕的会议和短会议之间连续切换 20 次，检查取消旧请求、读库期间到达的译文、逐句编辑和离开后的内存释放。Windows 在 2,000 条字幕的记录中验证取消 SQLite 读取，以及合并读取期间到达的定稿和译文。
- 更新同一句字幕不产生重复记录。手动校正发言人时，验证同一识别流内的相同编号、其他编号和暂停后复用的编号互不混淆。中英文检索、笔记过滤、SRT 和 WebVTT 毫秒格式正确。
- 构建本地识别程序后，使用 macOS 合成英文语音，检查同一模型连续处理三次的结果、临时和定稿字幕的关联、无声轨及结束时队列排空。Mac 另用模拟识别进程分别检查单个 WAV 不可读时继续识别下一段，以及识别进程退出后清除两条音轨的临时文字。补全测试混合了丢失的分段、已定稿分段、只覆盖部分时段的云端字幕和笔记，验证仅补全缺失分段。再次检查时使用不存在的识别程序路径，确保只剩静音和已有字幕时不会重复加载模型。
- Go 测试覆盖 PCM 分包和合成 Transcribe 事件。Mac 和 Windows 检查程序分别启动本地模拟进程，验证识别参数、PCM、暂停后的字幕偏移、临时字幕与定稿的 ID 和 Converse 管道，不联网调用 AWS。Mac 还检查系统声音长时间中断后的新时间基准，Windows 另测模拟翻译和纪要解析。两端测试同一段识别结果中两位发言人的分句及预览中断。用合成的 Bedrock 消息检查截断、上下文超限、过滤、空回复与正常结束，并验证模拟进程返回不完整内容后原有纪要仍保存在 SQLite。两端模拟同时提交两轨各 20 条翻译，检查每轨有序、轨间并发、取消和笔记排除。

## 仍需真机验证

- [ ] 首次打开设置时检查麦克风和屏幕录制状态，分别允许和拒绝，返回应用后再次检查。确认仅授权时没有新会议或媒体文件。麦克风使用 [AVCaptureDevice.authorizationStatus](https://developer.apple.com/documentation/avfoundation/avcapturedevice/authorizationstatus%28for%3A%29)，屏幕权限使用 [CGPreflightScreenCaptureAccess](https://developer.apple.com/documentation/coregraphics/cgpreflightscreencaptureaccess%28%29) 和 [CGRequestScreenCaptureAccess](https://developer.apple.com/documentation/coregraphics/cgrequestscreencaptureaccess%28%29)。离线仅用合成错误检查拒绝提示与其他错误的区分。
- [ ] 设备切换、外放回声、睡眠唤醒和重新录制。
- [ ] 用音画同步测试源连续录制一小时，测首尾偏差、字幕延迟、内存、CPU 和操作响应时间。
- [ ] 检查暂停、单独关麦、切换显示器与窗口、目标窗口退出、视频尾段写入和异常退出恢复。
- [ ] 逐个测试全屏、多桌面、隐藏所有入口时的恢复、字幕穿透、第三方共享接收端可见性。
- [ ] 在允许的 AWS 测试账号上用非敏感样本确认实时识别、翻译、纪要、断网和凭据失效。检查双流费用。
- [ ] Windows 客户端单独验收。调整窗口宽度检查三栏与紧凑模式之间保留分类，搜索后逐个定位，回放时切换分类，再从历史会议返回正在录制的内容。用测试会议确认打开文件夹、回收站和取消删除。切换默认麦克风和指定麦克风，断开指定设备后检查设置及启动提示。回看历史时按笔记快捷键，确认返回正在录制的会议。Go 辅助程序可交叉编译，不代表 Windows 界面和采集已完成。

## 结尾静音

Mac 合成 9 秒会议，仅在第 2 至 3 秒和第 5 至 6 秒提供声音。检查全部 144,000 个采样、M4A、MP3 和 MP4 的时长，并确认原始 WAV 数量不变。Windows 混音检查第 10 秒结束的音频延伸到第 12 秒，并从第 9.5 秒跳转读取。Windows CI 还检查 MP3、M4A 和画面晚于声音结束的 MP4。

## 一小时媒体压力测试

运行 `scripts/test.sh --hour`，在临时目录中加速生成两条各 3,600 秒的合成音轨，约 230 MB。在第 1,800 秒模拟暂停 60 秒再恢复。检查 1,200 个 WAV 分段、异常退出后的时长恢复、双轨合成和总时长。使用 AVAssetReader 在两条合成音轨的第 0、6、1,800、3,599.9 秒逐一核对已知采样值。将整场合成内容导出为 M4A，检测到编码临时文件后取消，核对原有目标文件和临时文件清理。另测取消双语字幕导出后重新导出及 Markdown、SRT、VTT 内容。

运行 `dotnet run --project windows/Checks -c Release -- --hour` 可单独检查 Windows 的 C# 混音器。连续读取 5,760 万个采样，核对 600 组分段首尾标记，并跳转到开头、中间和接近结尾的三处分段边界。两端都在临时目录测试，结束后清理媒体。合成测试不能代替一小时的实际设备录制。

## 记录库、回顾与日历

- 使用临时 SQLite 目录检查早期记录导入、逐条更新、分词检索、短关键词与标点、索引清除和只读查询。测试结束后移除临时目录。
- 使用合成的日程检查时间边界、重复候选、手改标题及参会人搜索，不访问本机日历。Windows 和 Mac 互读日历标题、起始时间和姓名。Windows 真机还需验证已运行的经典版 Outlook、禁用访问、跨时区和重复日程。重复日程的筛选顺序见 [Microsoft Outlook Items.IncludeRecurrences](https://learn.microsoft.com/en-us/office/vba/api/outlook.items.includerecurrences)。
- 使用模拟模型检查本地日期、项目分组、优先复用纪要和日报回读。跨会议问答检查同名字幕的跨会议隔离、项目权重、检索范围和引用时间戳。

## Mac 录屏尺寸切换

在 8 秒双轨音频中按顺序加入三段不同分辨率的横、竖、横屏录制。检查合成时间轴，并抽取导出视频中的 6 帧，每帧横向取 5 个像素，验证居中缩放、左右留黑、切回横屏和无画面时的黑帧。

## 中断恢复

合成一段 6 秒系统声音，在第 1、3 秒分别录制一秒的麦克风后静音。仅保留已写盘文件，验证重启后仍显示完整 6 秒。另移除一场未完成会议的模拟媒体目录，检查 Mac 和 Windows 的其他记录以及 SQLite 文字仍可访问。

## 会议删除

Windows C# 测试仅使用临时目录模拟回收站。先抛出移动失败异常，检查 SQLite 回滚，再移动目录，验证搜索、逐字稿、关联问答和日报同步清除，其他场次不受影响。Mac 与 Windows 共用删除触发器。两端分别检查默认永久保存、按时间清理已完成会议的媒体，以及文字与未完成录制的保留。Windows 额外检查不清理未封装的 MP4 和非录音文件。

## Windows 托盘

Windows 自动检查浮窗在显示器断开、字幕变高、窗口超出可用范围时的位置计算。高度依据 [DrawTextW](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-drawtextw) 的文本测量结果，定位使用 [MonitorFromWindow](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-monitorfromwindow)。测试还会创建并销毁三种状态的原生图标，不向桌面注册托盘。交互仍需真机验证，包括鼠标与键盘打开菜单、隐藏后恢复、录音中退出、资源管理器重启，以及恢复快捷键冲突时的入口保留。回调语义见 Microsoft [Shell_NotifyIconW](https://learn.microsoft.com/en-us/windows/win32/api/shellapi/nf-shellapi-shell_notifyiconw) 和 [NOTIFYICONDATAW](https://learn.microsoft.com/en-us/windows/win32/api/shellapi/ns-shellapi-notifyicondataw)。

## Windows 合成视频

在 Windows 上运行 `dotnet run --project windows/VideoChecks -c Release`。使用内存中的 30 帧合成 BGRA 画面，通过正式编码器生成静音 MP4，验证起点文件名、尺寸、时长和临时文件封装。将两段视频加入一条 9 秒合成双轨录音，在 2.5 秒、6 秒位置放置画面，检查五段时间轴和 MP4 的混合音轨及总时长。测试不打开桌面捕获，不涵盖显卡驱动、窗口缩放、跨屏或真实共享可见性。

## 双端格式往返测试

在同时安装 .NET 8、Swift 和 Mac 构建依赖的机器上执行 `scripts/test-exchange.sh`。测试在临时目录里先用 C# 生成一条麦克风录音、字幕和元数据，再通过 Swift 读取音频并补写另一条音轨、纪要、人工发言人姓名和笔记，最后由 C# 验证日期、姓名、全文检索与两轨叠加后的样本值。两端还会写入并相互解析日历关联、按项目汇总的日报及问答来源引用。测试不读写个人记录库。

`dotnet run --project windows/Checks` 可单独测试 C# 音轨、暂停与静音前后六个 WAV 分段的异步定稿、补全缺失字幕及取消、按识别流批量改名、异步译文和修订后的全文检索、1 万条字幕中的重叠与静音区间定位、SQLite、Markdown 和双语字幕导出。在 Windows 上还会用 Media Foundation 将同一段合成录音编码成 MP3 和 M4A，重新读取并检查时长。Mac 本地构建和合成语音测试完成后，可以使用 `dotnet run --project windows/Checks -- .build/speech/agent-speech .build/ggml-tiny.bin .build/test-speech.wav` 验证 C# 与原生识别进程的通信。
