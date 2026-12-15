using Cue = PersonalAgent.Core.Cue;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using PersonalAgent.Core;
using Windows.Graphics;

namespace PersonalAgent;

public partial class App : Application
{
    MainWindow? window;

    public App() => InitializeComponent();

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        window = new MainWindow();
        window.Activate();
    }
}

sealed partial class MainWindow : Window
{
    readonly Library library = new(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        "PersonalAgent", "Meetings"));
    readonly ListView meetings = new();
    readonly ListView transcript = new();
    TranscriptRows rows = new([]);
    CancellationTokenSource? reading;
    Task transcriptTask = Task.CompletedTask;
    int searchVersion;
    string displayedQuery = "";
    LiveCaptions liveCaptions = new();
    readonly TextBox search = new() { PlaceholderText = "搜索会议或逐字稿" };
    readonly TextBox note = new() { PlaceholderText = "写下笔记并按回车" };
    readonly TextBlock status = new() { Text = "就绪 · 录制前请先征得与会者同意", TextWrapping = TextWrapping.Wrap };
    readonly TextBlock preview = new() { TextWrapping = TextWrapping.Wrap, FontSize = 18 };
    readonly TextBlock title = new() { Text = "个人会议助手", FontSize = 25, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold };
    readonly Button record = new() { Content = "开始录音" };
    readonly Button pause = new() { Content = "暂停" };
    readonly Button mute = new() { Content = "关闭麦克风" };
    readonly Button reconnect = new() { Content = "重连字幕", Visibility = Visibility.Collapsed };
    readonly Button mark = new() { Content = "标记重点" };
    readonly Button play = new() { Content = "回放" };
    readonly DispatcherTimer timer = new() { Interval = TimeSpan.FromMilliseconds(500) };
    Capture? capture;
    LocalSpeech? speech;
    Meeting? active;
    bool stopping;
    bool quitting;
    Meeting? Selected => meetings.SelectedItem as Meeting;

    public MainWindow()
    {
        Title = "Personal Agent";
        desktop = new Desktop(WinRT.Interop.WindowNative.GetWindowHandle(this),
            key => DispatcherQueue.TryEnqueue(() => Shortcut(key)));
        ApplyDesktop();
        if (desktop.MissingKeys.Length > 0) status.Text = "快捷键已被占用：" + desktop.MissingKeys;
        var area = Microsoft.UI.Windowing.DisplayArea.GetFromWindowId(AppWindow.Id,
            Microsoft.UI.Windowing.DisplayAreaFallback.Primary).WorkArea;
        AppWindow.Resize(new SizeInt32(Math.Min((int)(1240 * desktop.Scale), area.Width),
            Math.Min((int)(760 * desktop.Scale), area.Height)));
        var root = new Grid { Padding = new Thickness(20), ColumnSpacing = 22 };
        root.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        root.ColumnDefinitions.Add(new ColumnDefinition());
        root.Children.Add(LibraryPane(root));
        var detail = new Grid { RowSpacing = 14 };
        for (var i = 0; i < 6; i++) detail.RowDefinitions.Add(new RowDefinition
            { Height = i == 4 ? new GridLength(1, GridUnitType.Star) : GridLength.Auto });
        var controls = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        var settings = new Button { Content = "设置" };
        settings.Click += async (_, _) => await Settings();
        minutes.Click += async (_, _) => await ShowMinutes();
        export.Click += async (_, _) => await ExportMeeting();
        reconnect.Click += (_, _) =>
        {
            if (stopping || capture == null) return;
            capture.ReconnectCaptions(liveCaptions.BeginReconnect());
            ShowRecent();
        };
        foreach (var button in new Control[] { record, pause, mute, reconnect, mark, screen, play, minutes, export, follow, settings }) controls.Children.Add(button);
        InstallPlayback();
        var context = new StackPanel { Spacing = 6 };
        context.Children.Add(preview);
        context.Children.Add(picture);
        context.Children.Add(transport);
        context.Children.Add(matches);
        var actions = new ScrollViewer { Content = controls, HorizontalScrollMode = ScrollMode.Enabled,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Auto, VerticalScrollBarVisibility = ScrollBarVisibility.Disabled };
        FrameworkElement[] layout = [MeetingHeader(), actions, StatusRow(), context, transcript, note];
        for (int i = 0; i < layout.Length; i++)
        {
            Grid.SetRow(layout[i], i);
            detail.Children.Add(layout[i]);
        }
        Grid.SetColumn(detail, 1);
        root.Children.Add(detail);
        Content = root;
        record.Click += async (_, _) => await Toggle();
        pause.Click += (_, _) => Shortcut('P');
        screen.Click += async (_, _) => await ToggleScreen();
        mute.Click += (_, _) => Shortcut('M');
        mark.Click += (_, _) => AddNote("重点");
        note.KeyDown += (_, e) =>
        {
            if (e.Key == Windows.System.VirtualKey.Enter && note.Text.Trim().Length > 0)
            {
                AddNote(note.Text);
                note.Text = "";
            }
        };
        transcript.ItemTemplate = (DataTemplate)Application.Current.Resources["CueTemplate"];
        transcript.IsItemClickEnabled = true;
        transcript.RightTapped += async (_, e) =>
        {
            if (e.OriginalSource is FrameworkElement { DataContext: Cue cue } && Selected != null &&
                reading == null && active == null && !draining.Contains(Selected.Id) && repairing != Selected.Id)
            {
                e.Handled = true;
                await EditCue(Selected, cue);
            }
        };
        timer.Tick += (_, _) => Refresh();
        AppWindow.Closing += async (_, e) =>
        {
            if (deleting || pruning != null || savingEdit != null) { e.Cancel = true; return; }
            if (active == null && !stopping && draining.Count == 0 && !exporting) return;
            e.Cancel = true;
            quitting = true;
            cancelExport?.Cancel();
            if (!stopping && active != null) await Toggle();
            else Refresh();
        };
        Closed += (_, _) =>
        {
            closed = true;
            reading?.Cancel();
            cancelRepair?.Cancel();
            foreach (var pending in translations.Values) pending.Cancel();
            foreach (var pending in summarizing.Values) pending.Cancel();
            desktop.Dispose();
            StopPlayback();
            ClosePicture();
            library.Dispose();
        };
        Load();
        Refresh();
    }

    async Task SelectMeeting()
    {
        reading?.Cancel();
        reading = null;
        UpdateHeader();
        media = default;
        rows = new TranscriptRows([]);
        UpdateMatches();
        transcript.ItemsSource = rows;
        ResetPlayback();
        if (Selected is not { } meeting) { Refresh(); return; }
        using var request = new CancellationTokenSource();
        reading = request;
        Refresh();
        try
        {
            var saved = await library.TranscriptAsync(meeting.Id, request.Token);
            if (request.IsCancellationRequested) return;
            var loaded = new TranscriptRows(saved);
            // Final captions and translations may arrive after the read snapshot.
            foreach (var cue in rows) loaded.Upsert(cue);
            rows = loaded;
            transcript.ItemsSource = rows;
            if (active?.Id != meeting.Id && !mediaRemoved)
            {
                var folder = library.Folder(meeting.Id);
                var available = await Task.Run(() => MeetingMedia.Inspect(folder, meeting), request.Token);
                if (request.IsCancellationRequested) return;
                media = available;
                seek.Maximum = Math.Max(0.1, media.Duration);
            }
            if (active?.Id == meeting.Id && follow.IsChecked == true && rows.Count > 0)
                transcript.ScrollIntoView(rows[^1]);
            else DisplayPosition(seek.Value);
            UpdateMatches();
        }
        catch (OperationCanceledException) { }
        catch (Exception ex) { if (!request.IsCancellationRequested) status.Text = ex.Message; }
        finally
        {
            if (reading == request)
            {
                reading = null;
                if (!closed) Refresh();
            }
        }
    }

    void Refresh()
    {
        UpdateOverlay();
        UpdateMeters();
        bool running = capture != null;
        reconnect.Visibility = running && !stopping && liveCaptions.CanReconnect ? Visibility.Visible : Visibility.Collapsed;
        backToLive.Visibility = running && active?.Id != Selected?.Id ? Visibility.Visible : Visibility.Collapsed;
        record.IsEnabled = !stopping && !quitting;
        daily.IsEnabled = recall.IsEnabled = !running && !stopping && draining.Count == 0;
        record.Content = running ? "停止" : "开始录音";
        pause.IsEnabled = mute.IsEnabled = mark.IsEnabled = note.IsEnabled = running && !stopping;
        pause.Content = capture?.Paused == true ? "继续" : "暂停";
        mute.Content = capture?.Muted == true ? "开启麦克风" : "关闭麦克风";
        pause.Visibility = mute.Visibility = mark.Visibility = note.Visibility =
            running ? Visibility.Visible : Visibility.Collapsed;
        minutes.Visibility = running ? Visibility.Collapsed : Visibility.Visible;
        export.Visibility = running && !exporting ? Visibility.Collapsed : Visibility.Visible;
        play.IsEnabled = HasMedia && Selected!.Id != active?.Id;
        play.Visibility = !running && HasMedia ? Visibility.Visible : Visibility.Collapsed;
        bool ready = reading == null && Selected != null && Selected.Id != active?.Id && pruning != Selected.Id &&
            !draining.Contains(Selected.Id) && repairing != Selected.Id;
        bool generating = ready && summarizing.ContainsKey(Selected!.Id);
        minutes.Content = generating ? "停止生成" : "纪要";
        minutes.IsEnabled = ready;
        bool translating = ready && translations.ContainsKey(Selected!.Id);
        export.IsEnabled = cancelExport != null ? !cancelExport.IsCancellationRequested :
            !quitting && ready && (HasMedia || !translating);
        repair.Visibility = !running && Selected != null && ((HasMedia && media.Audio) || translating || repairing != null)
            ? Visibility.Visible : Visibility.Collapsed;
        discard.IsEnabled = !running && !stopping && ready && !generating && !exporting && !translating;
        repair.Content = repairing != null ? "停止补全" : translating ? "停止翻译" : "本地补全字幕";
        repair.IsEnabled = repairing != null || translating || (ready && !generating && !exporting);
        trackPicker.Visibility = media.AudioTracks == 2 ? Visibility.Visible : Visibility.Collapsed;
        transport.Visibility = !running && HasMedia ? Visibility.Visible : Visibility.Collapsed;
        follow.Visibility = Selected != null && (running || HasMedia) ? Visibility.Visible : Visibility.Collapsed;
        follow.Content = running ? "跟随实时" : "跟随播放";
        if (capture != null)
            status.Text = (capture.Paused ? "已暂停 · " : "正在录音 · ") + TimeSpan.FromSeconds(capture.Seconds).ToString(@"hh\:mm\:ss");
        RefreshScreen();
    }

    async Task Toggle()
    {
        if (stopping || (quitting && active == null)) return;
        if (active == null)
        {
            cancelRepair?.Cancel();
            StopPlayback();
            ClosePicture();
            liveCaptions = new();
            videoError = "";
            preview.Text = "";
            active = Meeting.New(DateTimeOffset.Now);
            var meeting = active;
            try
            {
                library.Save(meeting);
                PrepareSpeech(meeting);
                capture = new Capture(library.Folder(meeting.Id), chunk => speech?.Submit(chunk),
                    error => DispatcherQueue.TryEnqueue(async () =>
                    {
                        if (closed || stopping || active?.Id != meeting.Id || capture == null) return;
                        await Toggle();
                        // Saving the last captions replaces the status line.
                        if (!closed) preview.Text = "录音已中断 · " + error;
                    }), micStream, systemStream, preferences.Microphone);
                capture.Start();
                OpenMeeting(meeting.Id);
                timer.Start();
                meterClock.Start();
                Refresh();
            }
            catch (Exception ex)
            {
                stopping = true;
                timer.Stop();
                meterClock.Stop();
                status.Text = ex.Message;
                try { capture?.Dispose(); }
                catch (Exception disposeError) { status.Text += " · " + disposeError.Message; }
                capture = null;
                Refresh();
                try { await FinishSpeech(); }
                catch (Exception speechError) { status.Text += " · " + speechError.Message; }
                if (translations.Remove(meeting.Id, out var queued)) queued.Cancel();
                active = null;
                stopping = false;
                if (Directory.Exists(library.Folder(meeting.Id)) && !AudioPart.Scan(library.Folder(meeting.Id)).Any()) library.RemoveEmpty(meeting.Id);
                Refresh();
                if (quitting && draining.Count == 0 && !exporting) Close();
            }
            return;
        }
        var ended = CalendarLink.Timestamp(DateTimeOffset.Now);
        stopping = true;
        timer.Stop();
        meterClock.Stop();
        Refresh();
        var finishVideo = CloseScreen(false);
        status.Text = "保存中…";
        var finished = active;
        try
        {
            capture?.Dispose();
            var saved = active with { Finished = true, Duration = capture?.Seconds ?? 0, EndedAt = ended };
            library.Save(saved);
            finished = saved;
        }
        catch (Exception ex) { status.Text = ex.Message; }
        var pending = FinishSpeech();
        draining.Add(finished.Id);
        await finishVideo;
        capture = null;
        active = null;
        stopping = false;
        preview.Text = "";
        OpenMeeting(finished.Id);
        if (finished.Finished) status.Text = "录音已保存，正在写入剩余字幕…";
        Refresh();
        _ = CompleteRecording(finished, cloud, pending);
    }

    async Task CompleteRecording(Meeting finished, Cloud? service, Task pending)
    {
        string? error = null;
        try { await pending; }
        catch (Exception ex) { error = ex.Message; }
        draining.Remove(finished.Id);
        _ = FinishTranslations(finished.Id);
        if (quitting)
        {
            if (draining.Count == 0 && active == null && !stopping && !exporting) Close();
            return;
        }
        Refresh();
        if (!finished.Finished) return;
        if (active == null && Selected?.Id == finished.Id) status.Text = error ?? "已保存";
        _ = EnforceMediaLimit();
        await AfterRecording(finished, service);
    }

    void AddNote(string text)
    {
        if (active == null || capture == null) return;
        double at = capture.Seconds;
        SaveCue(active, new Cue(Guid.NewGuid().ToString(), at, at, null, text));
        if (!active.HasNotes)
        {
            active = active with { HasNotes = true };
            Load();
        }
    }

    void SaveCue(Meeting meeting, Cue cue)
    {
        library.Save(meeting.Id, cue);
        if (search.Text.Trim().Length > 0) _ = Search(refresh: true);
        if (Selected?.Id != meeting.Id) return;
        if (rows.Upsert(cue) && active?.Id == meeting.Id && follow.IsChecked == true)
            transcript.ScrollIntoView(rows[^1]);
    }
}
