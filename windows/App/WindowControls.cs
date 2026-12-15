using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using PersonalAgent.Core;

namespace PersonalAgent;

sealed partial class MainWindow
{
    readonly Preferences preferences;
    Action? interfaceChanged;
    ElementTheme InterfaceTheme => preferences.Appearance switch
    {
        "light" => ElementTheme.Light,
        "dark" => ElementTheme.Dark,
        _ => ElementTheme.Default
    };
    readonly Desktop desktop;
    bool hidden;
    bool dialogOpen;

    void ApplyDesktop()
    {
        desktop.Style(preferences.ClickThrough, preferences.Opacity, preferences.Size,
            ((FrameworkElement)Content).ActualTheme == ElementTheme.Dark);
        AppWindow.IsShownInSwitchers = !preferences.HideTaskbar || !desktop.CanRestore;
        UpdateOverlay();
    }

    void UpdateOverlay()
    {
        desktop.Tray.Update(!preferences.HideTray, new TrayState(capture != null, capture?.Paused == true,
            capture?.Muted == true, preferences.Captions, source != null, hidden));
        var state = capture?.Paused == true ? Ui.T("已暂停", "Paused") : capture?.Muted == true ? Ui.T("麦克风已关闭", "Microphone muted") : Ui.T("录制中", "Recording");
        var content = liveCaptions.Text(preferences.CaptionMode);
        if (liveCaptions.Warning.Length > 0) state += " · " + liveCaptions.Warning;
        if (content.Length == 0) content = liveCaptions.Warning.Length > 0 ? Ui.T("请在记录库查看详情", "See the library for details") : Ui.T("等待语音…", "Waiting for speech…");
        desktop.Update(!hidden && capture != null && preferences.Captions && !stopping, state + "   ·   " + content);
    }

    void Restore()
    {
        hidden = false;
        AppWindow.Show();
        Activate();
        UpdateOverlay();
    }

    async void Shortcut(char key)
    {
        try
        {
            if (closed) return;
            if (key == 'O') { Restore(); return; }
            if (key == 'H')
            {
                if (hidden) Restore();
                else { hidden = true; AppWindow.Hide(); UpdateOverlay(); }
                return;
            }
            if (dialogOpen || stopping || quitting) return;
            if (key == 'Q')
            {
                if (pruning != null || deleting) return;
                quitting = true;
                cancelExport?.Cancel();
                if (active != null) await Toggle();
                else if (draining.Count == 0 && !exporting) Close();
                else Refresh();
                return;
            }
            if (key == 'R') { await Toggle(); return; }
            if (key == 'L')
            {
                preferences.Captions = !preferences.Captions;
                preferences.Save();
                UpdateOverlay();
            }
            if (capture == null) return;
            switch (key)
            {
                case 'P': await PauseAll(); break;
                case 'V':
                    if (source == null && hidden) Restore();
                    await ToggleScreen();
                    break;
                case 'M': capture.ToggleMic(); break;
                case 'B': AddNote(Ui.T("重点", "Bookmark")); break;
                case 'N':
                    Restore();
                    if (active != null && Selected?.Id != active.Id) OpenMeeting(active.Id);
                    follow.IsChecked = true;
                    note.Focus(FocusState.Programmatic);
                    break;
            }
            Refresh();
        }
        catch (Exception ex) { preview.Text = ex.Message; }
    }

    async Task Settings()
    {
        if (dialogOpen) return;
        dialogOpen = true;
        try
        {
            var languages = new[] { "system", "zh-Hans", "en" };
            var appearances = new[] { "system", "light", "dark" };
            var system = Ui.T("跟随系统", "System");
            var interfaceLanguage = new ComboBox { Header = Ui.T("界面语言", "Interface Language"),
                ItemsSource = new[] { system, "简体中文", "English" },
                SelectedIndex = Math.Max(0, Array.IndexOf(languages, preferences.InterfaceLanguage)) };
            var appearance = new ComboBox { Header = Ui.T("外观", "Appearance"),
                ItemsSource = new[] { system, Ui.T("浅色", "Light"), Ui.T("深色", "Dark") },
                SelectedIndex = Math.Max(0, Array.IndexOf(appearances, preferences.Appearance)) };
            var devices = await Task.Run(Capture.Microphones);
            if (closed) return;
            if (!devices.Any(d => d.Id == preferences.Microphone))
                devices.Add((preferences.Microphone, Ui.T("已选麦克风不可用", "Selected microphone unavailable")));
            var microphone = new ComboBox { Header = Ui.T("麦克风（下次录音生效）", "Microphone · Next recording"),
                ItemsSource = devices.Select(d => d.Name).ToArray(),
                SelectedIndex = devices.FindIndex(d => d.Id == preferences.Microphone) };
            var captions = new CheckBox { Content = Ui.T("录音时显示悬浮字幕", "Show floating captions while recording"), IsChecked = preferences.Captions };
            // Keep the existing on-disk caption mode independent of the display language.
            var modes = new[] { "原文", "双语", "译文" };
            var modeIndex = Array.IndexOf(modes, preferences.CaptionMode);
            var mode = new ComboBox { Header = Ui.T("字幕内容", "Caption Display"), ItemsSource = new[] { Ui.T("原文", "Original"), Ui.T("双语", "Both"), Ui.T("译文", "Translation") },
                SelectedIndex = modeIndex < 0 ? 1 : modeIndex };
            var through = new CheckBox { Content = Ui.T("鼠标穿透（关闭后可拖动浮窗）", "Click through captions (turn off to drag)"), IsChecked = preferences.ClickThrough };
            var hide = new CheckBox { Content = Ui.T("隐藏任务栏和任务切换器入口", "Hide from taskbar and task switcher"), IsChecked = desktop.CanRestore && preferences.HideTaskbar,
                IsEnabled = desktop.CanRestore };
            var tray = new CheckBox { Content = Ui.T("隐藏系统托盘图标", "Hide system tray icon"), IsChecked = preferences.HideTray };
            var size = new Slider { Header = Ui.T("字号", "Text Size"), Minimum = 14, Maximum = 30, Value = preferences.Size };
            var opacity = new Slider { Header = Ui.T("不透明度", "Opacity"), Minimum = 25, Maximum = 100, Value = preferences.Opacity };
            var panel = new StackPanel { Spacing = 6 };
            foreach (var control in new Control[] { interfaceLanguage, appearance, microphone, captions, mode, through, hide, tray, size, opacity }) panel.Children.Add(control);
            panel.Children.Add(new TextBlock
            {
                Text = Ui.T("Ctrl + Alt + Shift 加以下字母\nR 录音　P 暂停　M 麦克风　B 重点\nN 笔记　L 字幕　V 录屏　H 隐藏或恢复\n", "Ctrl + Alt + Shift with these keys\nR Record   P Pause   M Mic   B Bookmark\nN Note   L Captions   V Screen   H Hide/show\n") +
                    (desktop.MissingKeys.Length == 0 ? "" : Ui.T("未能注册：", "Unavailable shortcuts — ") + desktop.MissingKeys + "\n") +
                    (desktop.ExclusionRequested ? Ui.T("已请求系统排除捕获，请在共享接收端验证。", "Capture exclusion requested. Verify on the receiving screen.") : Ui.T("系统未能排除捕获，共享前请隐藏窗口。", "Capture exclusion unavailable. Hide windows before sharing.")),
                TextWrapping = TextWrapping.Wrap
            });
            var calendar = new CheckBox { Content = Ui.T("关联经典版 Outlook 日历", "Link classic Outlook calendar"), IsChecked = preferences.Calendar };
            panel.Children.Add(calendar);
            panel.Children.Add(new TextBlock { TextWrapping = TextWrapping.Wrap,
                Text = Ui.T("结束录制或编辑会议时，只读已打开的经典版 Outlook 默认日历。唯一匹配时关联标题和参会人，多个匹配可手动选择。", "Reads the default calendar from open classic Outlook after recording or when editing a meeting. A single match links the event title and attendees. Choose manually if several overlap.") });
            panel.Children.Add(new TextBlock { Text = Ui.T("录音与录屏存储", "Audio and Video Storage"), FontSize = 18 });
            var usage = new TextBlock { Text = Ui.T("统计中…", "Calculating…") };
            panel.Children.Add(usage);
            _ = ShowUsage(usage);
            var limited = new CheckBox { Content = Ui.T("限制本地媒体容量", "Limit local media storage"), IsChecked = preferences.MediaLimitGB > 0 };
            var limit = new NumberBox { Header = Ui.T("媒体上限（GB）", "Media Limit (GB)"), Minimum = 1, Maximum = 2000,
                Value = preferences.MediaLimitGB > 0 ? preferences.MediaLimitGB : 20,
                SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact, IsEnabled = limited.IsChecked == true };
            limited.Checked += (_, _) => limit.IsEnabled = true;
            limited.Unchecked += (_, _) => limit.IsEnabled = false;
            panel.Children.Add(limited);
            panel.Children.Add(limit);
            panel.Children.Add(new TextBlock { TextWrapping = TextWrapping.Wrap,
                Text = Ui.T("默认永久保存。启用后，每次录制结束时按最旧优先永久清理已完成会议的音视频。文字、笔记和纪要保留。取消勾选可停止清理。", "By default, all media is kept. With a limit, each recording ends with permanent deletion of the oldest completed media first. Transcripts, notes and summaries are kept. Clear this option to disable cleanup.") });
            var config = preferences.Cloud;
            var region = new TextBox { Header = Ui.T("AWS 区域", "AWS Region"), Text = config.Region };
            var profile = new TextBox { Header = Ui.T("本机 AWS Profile（留空使用默认值）", "Local AWS Profile (blank uses default)"), Text = config.Profile };
            var language = new ComboBox { Header = Ui.T("识别语言", "Spoken Language"), ItemsSource = new[] { "auto", "zh-CN", "en-US" }, SelectedItem = config.Language };
            var recognition = new ComboBox { Header = Ui.T("实时识别", "Live Recognition"), ItemsSource = new[] { Ui.T("本机 Whisper", "Local Whisper"), "Amazon Transcribe", "AssemblyAI" },
                SelectedIndex = !config.Transcribe ? 0 : config.UseAssemblyAI ? 2 : 1 };
            var assemblyKey = new PasswordBox { Header = Ui.T("AssemblyAI API 密钥", "AssemblyAI API Key"), PlaceholderText = Ui.T("留空保留 Windows 凭据管理器中的密钥", "Leave blank to keep the saved key") };
            var removeAssembly = new CheckBox { Content = Ui.T("保存时删除已存的 AssemblyAI 密钥", "Remove saved AssemblyAI key on save") };
            removeAssembly.Checked += (_, _) => assemblyKey.IsEnabled = false;
            removeAssembly.Unchecked += (_, _) => assemblyKey.IsEnabled = true;
            var provider = new ComboBox { Header = Ui.T("文字服务", "Text Service"), ItemsSource = new[] { "Amazon Bedrock", "OpenAI" },
                SelectedIndex = config.UseOpenAI ? 1 : 0 };
            var model = new TextBox { Header = Ui.T("Bedrock 模型 ID", "Bedrock Model ID"), Text = config.Model };
            var openAIModel = new TextBox { Header = Ui.T("OpenAI 模型 ID", "OpenAI Model ID"), Text = config.OpenAIModel };
            var key = new PasswordBox { Header = Ui.T("OpenAI API 密钥", "OpenAI API Key"), PlaceholderText = Ui.T("留空保留 Windows 凭据管理器中的密钥", "Leave blank to keep the saved key") };
            var removeKey = new CheckBox { Content = Ui.T("保存时删除已存的 OpenAI 密钥", "Remove saved OpenAI key on save") };
            removeKey.Checked += (_, _) => key.IsEnabled = false;
            removeKey.Unchecked += (_, _) => key.IsEnabled = true;
            var target = new TextBox { Header = Ui.T("翻译目标语言", "Target Language"), Text = config.Target };
            var translate = new CheckBox { Content = Ui.T("翻译定稿字幕", "Translate final captions"), IsChecked = config.Translate };
            var summarize = new CheckBox { Content = Ui.T("结束后自动整理会议纪要", "Summarize meetings after recording"), IsChecked = config.Summarize };
            void ShowProvider()
            {
                var openAI = provider.SelectedIndex == 1;
                assemblyKey.Visibility = removeAssembly.Visibility = recognition.SelectedIndex == 2 ? Visibility.Visible : Visibility.Collapsed;
                region.Visibility = profile.Visibility = !openAI || recognition.SelectedIndex == 1 ? Visibility.Visible : Visibility.Collapsed;
                model.Visibility = openAI ? Visibility.Collapsed : Visibility.Visible;
                openAIModel.Visibility = key.Visibility = removeKey.Visibility = openAI ? Visibility.Visible : Visibility.Collapsed;
            }
            ShowProvider();
            recognition.SelectionChanged += (_, _) => ShowProvider();
            provider.SelectionChanged += (_, _) =>
            {
                translate.IsChecked = summarize.IsChecked = false;
                ShowProvider();
            };
            panel.Children.Add(new TextBlock { Text = Ui.T("语音与云服务 · 下次录音生效", "Speech and Cloud · Next recording"), FontSize = 18 });
            foreach (var control in new Control[] { language, recognition, assemblyKey, removeAssembly,
                region, profile, provider, model, openAIModel,
                key, removeKey, target, translate, summarize })
                panel.Children.Add(control);
            panel.Children.Add(new TextBlock { TextWrapping = TextWrapping.Wrap,
                Text = Ui.T("默认在本机运行 Whisper。开启云识别将向所选识别服务分两条流发送麦克风和系统声音。auto 支持会议中途切换普通话和英语。翻译向所选文字服务发送定稿文字，纪要发送逐字稿和笔记。按用量计费。切换服务后需重新开启自动翻译和纪要。", "Whisper runs locally by default. Cloud recognition sends microphone and system audio as two separate streams. Auto-detect supports Mandarin and English. Translation sends final captions. Summaries send transcripts and notes. Usage charges apply. Re-enable automatic translation and summaries after switching services.") });
            var dialog = new ContentDialog
            {
                Title = Ui.T("设置", "Settings"), XamlRoot = Content.XamlRoot, RequestedTheme = InterfaceTheme, Content = new ScrollViewer { Content = panel, MaxHeight = 480 },
                PrimaryButtonText = Ui.T("保存", "Save"), CloseButtonText = Ui.T("取消", "Cancel")
            };
            if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
            if (limited.IsChecked == true && (!double.IsFinite(limit.Value) || limit.Value != Math.Truncate(limit.Value)))
            {
                status.Text = Ui.T("媒体上限需填写 1 至 2000 的整数，设置未保存。", "Enter a whole number from 1 to 2000 for the media limit. Settings weren’t saved.");
                return;
            }
            int requested = limited.IsChecked == true ? (int)limit.Value : 0;
            if (!await ConfirmLimit(requested) || closed) return;
            if (recognition.SelectedIndex == 2)
            {
                if (removeAssembly.IsChecked == true) ServiceKey.AssemblyAI.Remove();
                else if (!string.IsNullOrWhiteSpace(assemblyKey.Password)) ServiceKey.AssemblyAI.Save(assemblyKey.Password.Trim());
            }
            if (provider.SelectedIndex == 1)
            {
                if (removeKey.IsChecked == true) ServiceKey.OpenAI.Remove();
                else if (!string.IsNullOrWhiteSpace(key.Password)) ServiceKey.OpenAI.Save(key.Password.Trim());
            }
            preferences.MediaLimitGB = requested;
            preferences.Microphone = devices[microphone.SelectedIndex].Id;
            preferences.Calendar = calendar.IsChecked == true;
            preferences.InterfaceLanguage = languages[interfaceLanguage.SelectedIndex];
            preferences.Appearance = appearances[appearance.SelectedIndex];
            preferences.CaptionMode = modes[mode.SelectedIndex];
            preferences.Captions = captions.IsChecked == true;
            preferences.ClickThrough = through.IsChecked == true;
            preferences.HideTaskbar = hide.IsChecked == true;
            preferences.HideTray = tray.IsChecked == true;
            preferences.Opacity = (int)opacity.Value;
            preferences.Size = (int)size.Value;
            preferences.Cloud = new CloudSettings
            {
                Region = region.Text.Trim(), Profile = profile.Text.Trim(), Model = model.Text.Trim(),
                UseOpenAI = provider.SelectedIndex == 1, OpenAIModel = openAIModel.Text.Trim(),
                Language = (string)language.SelectedItem, Target = target.Text.Trim(),
                Transcribe = recognition.SelectedIndex != 0, UseAssemblyAI = recognition.SelectedIndex == 2,
                Translate = translate.IsChecked == true,
                Summarize = summarize.IsChecked == true
            };
            preferences.Save();
            ((FrameworkElement)Content).RequestedTheme = InterfaceTheme;
            var ready = status.Text == ReadyText;
            var wasEnglish = Ui.English;
            Ui.SetLanguage(preferences.InterfaceLanguage);
            if (wasEnglish != Ui.English)
            {
                if (ready) status.Text = ReadyText;
                interfaceChanged?.Invoke();
                var selectedCue = transcript.SelectedItem;
                transcript.ItemsSource = null;
                transcript.ItemsSource = rows;
                transcript.SelectedItem = selectedCue;
                if (selectedCue != null) transcript.ScrollIntoView(selectedCue);
                Load();
                Refresh();
            }
            if (capture != null) ShowRecent();
            ApplyDesktop();
        }
        catch (Exception ex) { status.Text = ex.Message; }
        finally { dialogOpen = false; }
    }
}
