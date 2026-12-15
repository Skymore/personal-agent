# Personal Agent

个人会议助手，以 macOS 原生录制、实时字幕和会后回看为核心。项目正在开发，功能范围和分阶段计划见[产品设计](docs/requirements.md)。

Swift 6 工具链，macOS 15 及以上。请在获得与会者同意后录制。

## Mac 本地构建

安装 Command Line Tools、CMake 和 Go 1.24+，在项目根目录执行以下命令。

```sh
./scripts/build.sh
./scripts/test.sh
open ".build/Personal Agent.app"
```

构建会下载并编译 [whisper.cpp](https://github.com/ggml-org/whisper.cpp) 和多语言 Tiny 模型。本机临时签名，仅供开发测试。第一次开始录音需要允许麦克风和屏幕与系统音频录制权限。请使用打包后的 App 启动。

## 操作

全局组合键为 Control + Option + Command 加下列字母。

| 按键 | 操作 |
| --- | --- |
| R | 开始或结束录音 |
| P | 暂停或继续 |
| M | 关闭或恢复麦克风轨 |
| B | 添加重点标记 |
| L | 切换字幕 |
| H | 隐藏或恢复窗口 |

在记录库里点击逐字稿可跳转回放。点击标题旁的铅笔修改标题和项目，通过更多菜单导出 Markdown、SRT、WebVTT 或混合 M4A。原始音频按麦克风和系统声音分别存放在 `~/Library/Application Support/PersonalAgent/Meetings`。每轨约 6 秒写入一个 WAV 文件，异常退出时未写入的尾段可能丢失。双轨约占 230 MB/小时。当前版本不会自动清理媒体。

## 验证边界

开发版使用短片段增量识别，分段交界处可能断词。系统声音标签仅代表音轨。第三方共享可见性需在目标会议客户端的接收端实测，不能依赖浮窗自动隐藏。请先使用非敏感内容试录并回放检查。

## AWS（可选）

默认只使用本地识别。设置 → AWS 中指定区域和本机 AWS Profile，留空使用 AWS SDK 默认凭据链。不要将密钥填入项目或模型 ID。云端选项从下一次录音开始生效。

* Amazon Transcribe Streaming 分别接收麦克风和系统声音的 16 kHz 单声道 PCM，按两条流计费。自动检测在英文和普通话间选择，系统音轨请求说话人标签。暂停时关闭流，恢复后重新计时，编号可能变化。
* Amazon Bedrock 通过 Converse 调用指定的模型 ID。开启翻译将发送每段定稿文字，生成纪要将发送逐字稿和笔记。也可在记录的更多菜单中手动发起。云端失败时原始音频仍写入本机。
* `cloud/` 是两平台可共用的 Go 命令行程序，通过标准输入和输出传递内容。测试使用构造的 AWS 事件，不产生云端请求。实际可用性取决于区域、模型授权和服务配置。
