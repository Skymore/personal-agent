# Personal Agent 界面设计提示词

以下提示词结合会议场景整理，可直接用于设计与验收。Apple 指南提供设计依据，提示词由本项目编写。

## Mac 记录库

> 设计一个原生 macOS 会议记录库。打开后让用户能立即回答三个问题：现在是否在录制，正在看哪场会议，下一步能做什么。用可调整的分栏承载分类、会议列表和逐字稿。标题、会议时间、项目和发言依次分层，使用系统文字样式、SF Symbols 和等宽数字。录制与暂停同时显示图标和文字。把导出、补全字幕、生成纪要放进会议菜单。第一次打开时解释双轨录制并提供权限入口，搜索无结果时提供清除筛选。检查缩窄窗口和较长英文文案，确保核心操作始终可达。

参考 [Apple 的 macOS 设计指南](https://developer.apple.com/design/human-interface-guidelines/designing-for-macos/) 和[侧边栏指南](https://developer.apple.com/design/human-interface-guidelines/sidebars)。

## 字幕与回看

> 让用户在通话中一眼分清自己的声音、系统音频和笔记。时间戳使用等宽数字，发言人和来源图标在同一行，正文优先，译文在下一行。临时字幕在原位置更新，避免整页动画。用户上滚阅读时停止跟随，保留回到实时的入口。用两万条合成双语发言测试更新、追加、点击回放和跳转，检查滚动区域的实际可见位置。

参考 [Apple 的文字设计指南](https://developer.apple.com/design/human-interface-guidelines/writing) 和[按钮指南](https://developer.apple.com/design/human-interface-guidelines/buttons)。

## 中英文和浅深色

> 把界面语言、识别语言、翻译目标分开。界面语言和外观均默认跟随系统，允许手动切换。切换时保留当前会议、输入中的笔记和录制状态，绝不重写原文或人名。正文、背景、分隔线采用系统语义颜色。浅色浮窗用深色正文和深青译文，深色浮窗用浅色正文和薄荷色译文。分别检验中文和英文、浅色和深色、长句和静音、最小宽度和最大字号。出现错误时告诉用户哪些内容已保存、哪些操作还能继续。

参考 [Apple 的深色模式指南](https://developer.apple.com/design/human-interface-guidelines/dark-mode) 和[颜色指南](https://developer.apple.com/design/human-interface-guidelines/color)。手动覆盖外观是本应用的用户需求。
