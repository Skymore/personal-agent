using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using PersonalAgent.Core;

namespace PersonalAgent;

sealed partial class MainWindow
{
    StreamingTrack? micStream, systemStream;
    Cloud? cloud;
    bool closed;
    readonly HashSet<string> draining = [];
    readonly Dictionary<string, CancellationTokenSource> summarizing = [];
    readonly Dictionary<string, CaptionTranslations> translations = [];
    readonly Button minutes = new();

    readonly Button repair = new();
    string? repairing;
    CancellationTokenSource? cancelRepair;

    string LocalLanguage => preferences.Cloud.Language switch { "en-US" => "en", "zh-CN" => "zh", _ => "auto" };

    async Task RepairCaptions()
    {
        if (cancelRepair != null) { cancelRepair.Cancel(); return; }
        if (Selected is not { } meeting || active != null) return;
        if (translations.Remove(meeting.Id, out var pending))
        {
            pending.Cancel();
            status.Text = Ui.T("已停止翻译，已保存的译文会保留。", "Translation stopped. Saved translations are kept.");
            Refresh();
            return;
        }
        using var stop = new CancellationTokenSource();
        cancelRepair = stop;
        repairing = meeting.Id;
        Refresh();
        status.Text = Ui.T("检查缺失的字幕…", "Checking for missing captions…");
        try
        {
            var folder = library.Folder(meeting.Id);
            var existing = rows.ToArray();
            var parts = await Task.Run(() => AudioPart.Missing(folder, existing));
            if (closed || stop.IsCancellationRequested) return;
            if (parts.Count == 0) { status.Text = Ui.T("没有缺失字幕的音频分段", "No missing captions"); return; }
            var dir = AppContext.BaseDirectory;
            var queue = DispatcherQueue;
            int done = 0, added = 0;
            string? error = null;
            var worker = new LocalSpeech(Path.Combine(dir, "agent-speech.exe"), Path.Combine(dir, "ggml-tiny.bin"),
                (cue, _) => queue.TryEnqueue(() =>
                {
                    if (closed || stop.IsCancellationRequested) return;
                    try
                    {
                        if (cue.Text.Length > 0) { SaveCue(meeting, cue); added++; }
                        done++;
                        status.Text = Ui.T($"正在本机补全字幕 · {done}/{parts.Count}", $"Filling captions locally · {done}/{parts.Count}");
                    }
                    catch (Exception ex) { error = ex.Message; stop.Cancel(); }
                }), message => error = message, LocalLanguage, stop.Token);
            foreach (var part in parts)
                worker.Submit(new(Path.GetFileName(part.File), part.Track, part.Frame, [], part.File));
            await worker.Finish();
            if (closed) return;
            await DrainCaptions();
            if (!closed && active == null)
                status.Text = error ?? (stop.IsCancellationRequested ? Ui.T("已停止", "Stopped") : Ui.T("补全完成", "Captions complete")) + Ui.T($" · 已添加 {added} 条字幕", $" · Captions added · {added}");
        }
        catch (Exception ex) { if (!closed && active == null) status.Text = ex.Message; }
        finally
        {
            repairing = null;
            cancelRepair = null;
            if (!closed) Refresh();
        }
    }

    async Task FinishTranslations(string id)
    {
        if (!translations.TryGetValue(id, out var queue)) return;
        await queue.Finish();
        if (closed || !translations.Remove(id)) return;
        Refresh();
    }

    Cloud CreateCloud() => new(Path.Combine(AppContext.BaseDirectory, "agent-cloud.exe"), preferences.Cloud,
        ServiceKey.OpenAI.Read, ServiceKey.AssemblyAI.Read);

    void PrepareSpeech(Meeting meeting)
    {
        var dir = AppContext.BaseDirectory;
        var service = cloud = CreateCloud();
        void Error(string source, string text, long start = 0) => DispatcherQueue.TryEnqueue(() =>
        {
            if (closed || active?.Id != meeting.Id) return;
            liveCaptions.Fail(source, text, start);
            ShowRecent();
        });
        void Deliver(Cue cue, bool final, long start) => DispatcherQueue.TryEnqueue(() =>
        {
            if (closed || cue.Track == null) return;
            try
            {
                if (final && cue.Text.Length > 0) SaveCue(meeting, cue);
                if (active?.Id == meeting.Id)
                {
                    liveCaptions.Update(cue, final, start);
                    ShowRecent();
                }
                if (final && cue.Text.Length > 0) translations.GetValueOrDefault(meeting.Id)?.Submit(cue);
            }
            catch (Exception ex) { Error("local", ex.Message); }
        });

        if (service.Settings.Translate)
        {
            translations[meeting.Id] = new CaptionTranslations(async (cue, session, token) =>
            {
                try
                {
                    var translation = await Task.Run(() => session.Translate(service, cue.Text, token), token);
                    // Re-read the final speaker name after the editor commits on its own connection.
                    if (savingEdit != null) await savingEdit.Task;
                    if (closed || !translations.ContainsKey(meeting.Id) ||
                        library.GetCue(meeting.Id, cue.Id) is not { } latest ||
                        latest.Text != cue.Text || latest.Translation != null) return;
                    var translated = latest with { Translation = translation };
                    SaveCue(meeting, translated);
                    if (active?.Id == meeting.Id && liveCaptions.Translate(translated)) ShowRecent();
                }
                catch (Exception ex)
                {
                    if (!closed && translations.ContainsKey(meeting.Id) && (active == null || active.Id == meeting.Id))
                        preview.Text = Ui.T("字幕翻译失败 · ", "Caption translation failed · ") + ex.Message;
                }
            });
        }

        if (service.Settings.Transcribe)
        {
            micStream = new StreamingTrack(service, "mic", Deliver, (message, start) => Error("mic", message, start));
            systemStream = new StreamingTrack(service, "system", Deliver, (message, start) => Error("system", message, start));
        }
        else
        {
            speech = new LocalSpeech(Path.Combine(dir, "agent-speech.exe"), Path.Combine(dir, "ggml-tiny.bin"),
                (cue, final) => Deliver(cue, final, 0), message => Error("local", message), LocalLanguage);
        }
    }

    void ShowRecent()
    {
        var viewingLive = active != null && Selected?.Id == active.Id;
        if (viewingLive && reading == null)
        {
            var changed = rows.ShowPreviews(liveCaptions.Previews);
            if (changed && follow.IsChecked == true && rows.Count > 0) transcript.ScrollIntoView(rows[^1]);
        }
        var text = viewingLive ? "" : liveCaptions.Text(preferences.CaptionMode);
        string details = liveCaptions.Details;
        var message = liveCaptions.Warning + (details.Length == 0 ? "" : " · " + details);
        preview.Text = message.Length == 0 ? text : $"{message}\n{text}".TrimEnd();
        UpdateOverlay();
    }

    async Task FinishSpeech()
    {
        var pending = Task.WhenAll(speech?.Finish() ?? Task.CompletedTask, micStream?.Finish() ?? Task.CompletedTask,
            systemStream?.Finish() ?? Task.CompletedTask);
        speech = null;
        micStream = systemStream = null;
        await pending;
        await DrainCaptions();
    }

    async Task DrainCaptions()
    {
        var drained = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        DispatcherQueue.TryEnqueue(() => drained.SetResult());
        await drained.Task;
    }

    async Task Summarize(Meeting record, Cloud service)
    {
        using var stop = new CancellationTokenSource();
        if (!summarizing.TryAdd(record.Id, stop)) return;
        Refresh();
        try
        {
            var cues = await library.TranscriptAsync(record.Id, stop.Token);
            if (closed || cues.Count == 0) return;
            if (active == null) status.Text = Ui.T($"{service.Settings.ProviderName} 正在整理会议…", $"{service.Settings.ProviderName} is summarizing the meeting…");
            var result = await service.Summarize(record, cues, stop.Token);
            stop.Token.ThrowIfCancellationRequested();
            if (closed || library.Get(record.Id) is not { } latest) return;
            library.Save(latest.WithMinutes(result));
            if (active == null)
            {
                if (output == null) Load();
                status.Text = Ui.T("会议纪要已保存", "Summary saved");
            }
        }
        catch (OperationCanceledException) when (stop.IsCancellationRequested)
        {
            if (!closed && active == null) status.Text = Ui.T("已停止生成，已有纪要会保留。", "Generation stopped. Existing summaries are kept.");
        }
        catch (Exception ex) { if (!closed && active == null) status.Text = ex.Message; }
        finally { summarizing.Remove(record.Id); if (!closed) Refresh(); }
    }

    async Task ShowMinutes()
    {
        if (dialogOpen || Selected == null || library.Get(Selected.Id) is not { } meeting) return;
        if (summarizing.TryGetValue(meeting.Id, out var pending))
        {
            pending.Cancel();
            return;
        }
        dialogOpen = true;
        try
        {
            var summary = new TextBlock { IsTextSelectionEnabled = true, TextWrapping = TextWrapping.Wrap };
            var panel = new StackPanel { Spacing = 16 };
            panel.Children.Add(summary);
            panel.Children.Add(new TextBlock { TextWrapping = TextWrapping.Wrap, Opacity = 0.75,
                Text = Ui.T($"点击生成将向 {preferences.Cloud.ProviderName} 发送逐字稿和笔记，并更新纪要、默认标题与空白项目。按用量计费。", $"Generate sends the transcript and notes to {preferences.Cloud.ProviderName} and updates the summary, default title and empty project. Usage charges apply.") });
            var dialog = new ContentDialog
            {
                XamlRoot = Content.XamlRoot, RequestedTheme = InterfaceTheme, Title = Ui.T("会议纪要", "Meeting Summary"), CloseButtonText = Ui.T("关闭", "Close"),
                Content = new ScrollViewer { MaxHeight = 420, Content = panel },
                PrimaryButtonText = Ui.T("发送并生成", "Send and Generate"), IsPrimaryButtonEnabled = rows.Count > 0
            };
            string? jump = null;
            if (meeting.Summary.Length == 0) summary.Text = Ui.T("尚未生成纪要。", "No summary yet.");
            else
            {
                var cues = rows.ToArray();
                ShowLinks(summary, meeting.Summary, SourceLink.Summary(meeting.Summary, cues),
                    index => { jump = cues[index].Id; dialog.Hide(); });
            }
            var action = await dialog.ShowAsync();
            if (closed) return;
            if (jump != null) await JumpToCue(meeting.Id, jump);
            else if (action == ContentDialogResult.Primary)
                await Summarize(meeting, CreateCloud());
        }
        finally { dialogOpen = false; }
    }
}
