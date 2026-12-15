using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using PersonalAgent.Core;

namespace PersonalAgent;

sealed partial class MainWindow
{
    readonly Preferences preferences = Preferences.Load();
    readonly Desktop desktop;
    bool hidden;
    bool dialogOpen;

    void ApplyDesktop()
    {
        desktop.Style(preferences.ClickThrough, preferences.Opacity, preferences.Size);
        AppWindow.IsShownInSwitchers = !preferences.HideTaskbar || !desktop.CanRestore;
        UpdateOverlay();
    }

    void UpdateOverlay()
    {
        desktop.Tray.Update(!preferences.HideTray, new TrayState(capture != null, capture?.Paused == true,
            capture?.Muted == true, preferences.Captions, source != null, hidden));
        var state = capture?.Paused == true ? "已暂停" : capture?.Muted == true ? "麦克风已关闭" : "录制中";
        var content = liveCaptions.Text(preferences.CaptionMode);
        if (liveCaptions.Warning.Length > 0) state += " · " + liveCaptions.Warning;
        if (content.Length == 0) content = liveCaptions.Warning.Length > 0 ? "请在记录库查看详情" : "等待语音…";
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
                case 'B': AddNote("重点"); break;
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
            var devices = await Task.Run(Capture.Microphones);
            if (closed) return;
            if (!devices.Any(d => d.Id == preferences.Microphone))
                devices.Add((preferences.Microphone, "已选麦克风不可用"));
            var microphone = new ComboBox { Header = "麦克风（下次录音生效）",
                ItemsSource = devices.Select(d => d.Name).ToArray(),
                SelectedIndex = devices.FindIndex(d => d.Id == preferences.Microphone) };
            var captions = new CheckBox { Content = "录音时显示悬浮字幕", IsChecked = preferences.Captions };
            var mode = new ComboBox { Header = "字幕内容", ItemsSource = new[] { "原文", "双语", "译文" },
                SelectedItem = preferences.CaptionMode };
            var through = new CheckBox { Content = "鼠标穿透（关闭后可拖动浮窗）", IsChecked = preferences.ClickThrough };
            var hide = new CheckBox { Content = "隐藏任务栏和任务切换器入口", IsChecked = desktop.CanRestore && preferences.HideTaskbar,
                IsEnabled = desktop.CanRestore };
            var tray = new CheckBox { Content = "隐藏系统托盘图标", IsChecked = preferences.HideTray };
            var size = new Slider { Header = "字号", Minimum = 14, Maximum = 30, Value = preferences.Size };
            var opacity = new Slider { Header = "不透明度", Minimum = 25, Maximum = 100, Value = preferences.Opacity };
            var panel = new StackPanel { Spacing = 6 };
            foreach (var control in new Control[] { microphone, captions, mode, through, hide, tray, size, opacity }) panel.Children.Add(control);
            panel.Children.Add(new TextBlock
            {
                Text = "Ctrl + Alt + Shift 加以下字母\nR 录音　P 暂停　M 麦克风　B 重点\nN 笔记　L 字幕　V 录屏　H 隐藏或恢复\n" +
                    (desktop.MissingKeys.Length == 0 ? "" : "未能注册：" + desktop.MissingKeys + "\n") +
                    (desktop.ExclusionRequested ? "已请求系统排除捕获，请在共享接收端验证。" : "系统未能排除捕获，共享前请隐藏窗口。"),
                TextWrapping = TextWrapping.Wrap
            });
            var calendar = new CheckBox { Content = "关联经典版 Outlook 日历", IsChecked = preferences.Calendar };
            panel.Children.Add(calendar);
            panel.Children.Add(new TextBlock { TextWrapping = TextWrapping.Wrap,
                Text = "结束录制或编辑会议时，只读已打开的经典版 Outlook 默认日历。唯一匹配时关联标题和参会人，多个匹配可手动选择。" });
            panel.Children.Add(new TextBlock { Text = "录音与录屏存储", FontSize = 18 });
            var usage = new TextBlock { Text = "统计中…" };
            panel.Children.Add(usage);
            _ = ShowUsage(usage);
            var limited = new CheckBox { Content = "限制本地媒体容量", IsChecked = preferences.MediaLimitGB > 0 };
            var limit = new NumberBox { Header = "媒体上限（GB）", Minimum = 1, Maximum = 2000,
                Value = preferences.MediaLimitGB > 0 ? preferences.MediaLimitGB : 20,
                SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact, IsEnabled = limited.IsChecked == true };
            limited.Checked += (_, _) => limit.IsEnabled = true;
            limited.Unchecked += (_, _) => limit.IsEnabled = false;
            panel.Children.Add(limited);
            panel.Children.Add(limit);
            panel.Children.Add(new TextBlock { TextWrapping = TextWrapping.Wrap,
                Text = "默认永久保存。启用后，每次录制结束时按最旧优先永久清理已完成会议的音视频。文字、笔记和纪要保留。取消勾选可停止清理。" });
            var config = preferences.Cloud;
            var region = new TextBox { Header = "AWS 区域", Text = config.Region };
            var profile = new TextBox { Header = "本机 AWS Profile（留空使用默认值）", Text = config.Profile };
            var language = new ComboBox { Header = "识别语言", ItemsSource = new[] { "auto", "zh-CN", "en-US" }, SelectedItem = config.Language };
            var recognition = new ComboBox { Header = "实时识别", ItemsSource = new[] { "本机 Whisper", "Amazon Transcribe", "AssemblyAI" },
                SelectedIndex = !config.Transcribe ? 0 : config.UseAssemblyAI ? 2 : 1 };
            var assemblyKey = new PasswordBox { Header = "AssemblyAI API 密钥", PlaceholderText = "留空保留 Windows 凭据管理器中的密钥" };
            var removeAssembly = new CheckBox { Content = "保存时删除已存的 AssemblyAI 密钥" };
            removeAssembly.Checked += (_, _) => assemblyKey.IsEnabled = false;
            removeAssembly.Unchecked += (_, _) => assemblyKey.IsEnabled = true;
            var provider = new ComboBox { Header = "文字服务", ItemsSource = new[] { "Amazon Bedrock", "OpenAI" },
                SelectedIndex = config.UseOpenAI ? 1 : 0 };
            var model = new TextBox { Header = "Bedrock 模型 ID", Text = config.Model };
            var openAIModel = new TextBox { Header = "OpenAI 模型 ID", Text = config.OpenAIModel };
            var key = new PasswordBox { Header = "OpenAI API 密钥", PlaceholderText = "留空保留 Windows 凭据管理器中的密钥" };
            var removeKey = new CheckBox { Content = "保存时删除已存的 OpenAI 密钥" };
            removeKey.Checked += (_, _) => key.IsEnabled = false;
            removeKey.Unchecked += (_, _) => key.IsEnabled = true;
            var target = new TextBox { Header = "翻译目标语言", Text = config.Target };
            var translate = new CheckBox { Content = "翻译定稿字幕", IsChecked = config.Translate };
            var summarize = new CheckBox { Content = "结束后自动整理会议纪要", IsChecked = config.Summarize };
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
            panel.Children.Add(new TextBlock { Text = "语音与云服务 · 下次录音生效", FontSize = 18 });
            foreach (var control in new Control[] { language, recognition, assemblyKey, removeAssembly,
                region, profile, provider, model, openAIModel,
                key, removeKey, target, translate, summarize })
                panel.Children.Add(control);
            panel.Children.Add(new TextBlock { TextWrapping = TextWrapping.Wrap,
                Text = "默认在本机运行 Whisper。开启云识别将向所选识别服务分两条流发送麦克风和系统声音。auto 支持会议中途切换普通话和英语。翻译向所选文字服务发送定稿文字，纪要发送逐字稿和笔记。按用量计费。切换服务后需重新开启自动翻译和纪要。" });
            var dialog = new ContentDialog
            {
                Title = "设置", XamlRoot = Content.XamlRoot, Content = new ScrollViewer { Content = panel, MaxHeight = 480 },
                PrimaryButtonText = "保存", CloseButtonText = "取消"
            };
            if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
            if (limited.IsChecked == true && (!double.IsFinite(limit.Value) || limit.Value != Math.Truncate(limit.Value)))
            {
                status.Text = "媒体上限需填写 1 至 2000 的整数，设置未保存。";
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
            preferences.CaptionMode = (string)mode.SelectedItem;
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
            if (capture != null) ShowRecent();
            ApplyDesktop();
        }
        catch (Exception ex) { status.Text = ex.Message; }
        finally { dialogOpen = false; }
    }
}
