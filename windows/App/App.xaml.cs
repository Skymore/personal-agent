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
    readonly Dictionary<string, Cue> recent = [];
    readonly TextBox search = new() { PlaceholderText = "搜索会议或逐字稿" };
    readonly TextBox note = new() { PlaceholderText = "写下笔记并按回车" };
    readonly TextBlock status = new() { Text = "就绪 · 录制前请先征得与会者同意", TextWrapping = TextWrapping.Wrap };
    readonly TextBlock preview = new() { TextWrapping = TextWrapping.Wrap, FontSize = 18 };
    readonly TextBlock title = new() { Text = "个人会议助手", FontSize = 25, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold };
    readonly Button record = new() { Content = "开始录音" };
    readonly Button pause = new() { Content = "暂停" };
    readonly Button mute = new() { Content = "关闭麦克风" };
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
        AppWindow.Resize(new SizeInt32(1080, 700));
        var root = new Grid { Padding = new Thickness(20), ColumnSpacing = 22 };
        root.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(280) });
        root.ColumnDefinitions.Add(new ColumnDefinition());
        var sidebar = new Grid { RowSpacing = 12 };
        sidebar.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        sidebar.RowDefinitions.Add(new RowDefinition());
        var tools = new StackPanel { Spacing = 10 };
        recall.Click += async (_, _) => await RecallWindow();
        daily.Click += async (_, _) => await ReportsWindow();
        tools.Children.Add(daily);
        tools.Children.Add(recall);
        tools.Children.Add(search);
        sidebar.Children.Add(tools);
        Grid.SetRow(meetings, 1);
        sidebar.Children.Add(meetings);
        root.Children.Add(sidebar);
        var detail = new Grid { RowSpacing = 14 };
        for (var i = 0; i < 6; i++) detail.RowDefinitions.Add(new RowDefinition
            { Height = i == 4 ? new GridLength(1, GridUnitType.Star) : GridLength.Auto });
        var controls = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        var settings = new Button { Content = "设置" };
        settings.Click += async (_, _) => await Settings();
        minutes.Click += async (_, _) => await ShowMinutes();
        export.Click += async (_, _) => await ExportMeeting();
        foreach (var button in new Control[] { record, pause, mute, mark, screen, play, minutes, export, follow, settings }) controls.Children.Add(button);
        InstallPlayback();
        var context = new StackPanel { Spacing = 6 };
        context.Children.Add(preview);
        context.Children.Add(picture);
        context.Children.Add(transport);
        FrameworkElement[] layout = [MeetingHeader(), controls, status, context, transcript, note];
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
        search.TextChanged += async (_, _) => await Search();
        meetings.SelectionChanged += (_, _) => transcriptTask = SelectMeeting();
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
            if (deleting || pruning != null) { e.Cancel = true; return; }
            if (active == null && !stopping && draining.Count == 0) return;
            e.Cancel = true;
            quitting = true;
            if (!stopping && active != null) await Toggle();
            else Refresh();
        };
        Closed += (_, _) =>
        {
            closed = true;
            reading?.Cancel();
            cancelRepair?.Cancel();
            foreach (var pending in translations.Values) pending.Cancel();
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
        rows = new TranscriptRows([]);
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
            if (active?.Id == meeting.Id && follow.IsChecked == true && rows.Count > 0)
                transcript.ScrollIntoView(rows[^1]);
            else DisplayPosition(seek.Value);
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

    async Task Search()
    {
        int version = ++searchVersion;
        await Task.Delay(180);
        if (closed || version != searchVersion) return;
        var query = search.Text;
        if (query == displayedQuery) return;
        var root = library.Root;
        try
        {
            var items = await Task.Run(() =>
            {
                using var reader = new Library(root, readOnly: true);
                return reader.Meetings(query);
            });
            if (!closed && version == searchVersion) ShowResults(items, Selected?.Id);
        }
        catch (Exception ex) { if (!closed && version == searchVersion) status.Text = ex.Message; }
    }

    void Load(string? id = null)
    {
        searchVersion++;
        ShowResults(library.Meetings(search.Text), id ?? Selected?.Id);
    }

    void ShowResults(List<Meeting> items, string? id)
    {
        displayedQuery = search.Text;
        meetings.ItemsSource = items;
        meetings.SelectedItem = items.FirstOrDefault(m => m.Id == id) ?? items.FirstOrDefault();
    }

    void Refresh()
    {
        UpdateOverlay();
        bool running = capture != null;
        record.IsEnabled = !stopping && !quitting;
        daily.IsEnabled = recall.IsEnabled = !running && !stopping && draining.Count == 0;
        record.Content = running ? "停止" : "开始录音";
        pause.IsEnabled = mute.IsEnabled = mark.IsEnabled = note.IsEnabled = running && !stopping;
        pause.Content = capture?.Paused == true ? "继续" : "暂停";
        mute.Content = capture?.Muted == true ? "开启麦克风" : "关闭麦克风";
        pause.Visibility = mute.Visibility = mark.Visibility = note.Visibility =
            running ? Visibility.Visible : Visibility.Collapsed;
        minutes.Visibility = export.Visibility =
            running ? Visibility.Collapsed : Visibility.Visible;
        play.IsEnabled = HasMedia && Selected!.Id != active?.Id;
        play.Visibility = !running && HasMedia ? Visibility.Visible : Visibility.Collapsed;
        bool ready = reading == null && Selected != null && Selected.Id != active?.Id && pruning != Selected.Id &&
            !draining.Contains(Selected.Id) && repairing != Selected.Id;
        minutes.IsEnabled = ready && !summarizing.Contains(Selected!.Id);
        bool translating = ready && translations.ContainsKey(Selected!.Id);
        export.IsEnabled = !exporting && ready && (HasMedia || !translating);
        repair.Visibility = !running && Selected != null && (HasMedia || translating || repairing != null)
            ? Visibility.Visible : Visibility.Collapsed;
        discard.IsEnabled = !running && !stopping && minutes.IsEnabled && !exporting && !translating;
        repair.Content = repairing != null ? "停止补全" : translating ? "停止翻译" : "本地补全字幕";
        repair.IsEnabled = repairing != null || translating || (minutes.IsEnabled && !exporting);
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
            recent.Clear();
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
                        if (active?.Id == meeting.Id && !stopping) await Toggle();
                        status.Text = error;
                    }), micStream, systemStream, preferences.Microphone);
                capture.Start();
                search.Text = "";
                Load(meeting.Id);
                timer.Start();
                Refresh();
            }
            catch (Exception ex)
            {
                capture?.Dispose();
                capture = null;
                await FinishSpeech();
                if (translations.Remove(meeting.Id, out var queued)) queued.Cancel();
                if (Directory.Exists(library.Folder(meeting.Id)) && !AudioPart.Scan(library.Folder(meeting.Id)).Any()) library.RemoveEmpty(meeting.Id);
                active = null;
                status.Text = ex.Message;
                Refresh();
            }
            return;
        }
        var ended = CalendarLink.Timestamp(DateTimeOffset.Now);
        stopping = true;
        timer.Stop();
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
        Load(finished.Id);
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
            if (draining.Count == 0 && active == null && !stopping) Close();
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
    }

    void SaveCue(Meeting meeting, Cue cue)
    {
        library.Save(meeting.Id, cue);
        if (Selected?.Id != meeting.Id) return;
        if (rows.Upsert(cue) && active?.Id == meeting.Id && follow.IsChecked == true)
            transcript.ScrollIntoView(rows[^1]);
    }
}
