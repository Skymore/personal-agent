using Cue = PersonalAgent.Core.Cue;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using System.Collections.ObjectModel;
using NAudio.Wave;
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
    readonly ObservableCollection<Cue> rows = [];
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
    WasapiOut? output;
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
        sidebar.Children.Add(search);
        Grid.SetRow(meetings, 1);
        sidebar.Children.Add(meetings);
        root.Children.Add(sidebar);
        var detail = new Grid { RowSpacing = 14 };
        for (var i = 0; i < 6; i++) detail.RowDefinitions.Add(new RowDefinition
            { Height = i == 4 ? new GridLength(1, GridUnitType.Star) : GridLength.Auto });
        var controls = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        var settings = new Button { Content = "设置" };
        settings.Click += async (_, _) => await Settings();
        foreach (var button in new[] { record, pause, mute, mark, play, settings }) controls.Children.Add(button);
        FrameworkElement[] layout = [title, controls, status, preview, transcript, note];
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
        search.TextChanged += (_, _) => Load();
        meetings.SelectionChanged += (_, _) =>
        {
            StopPlayback();
            title.Text = Selected?.Title ?? "个人会议助手";
            rows.Clear();
            if (Selected != null) foreach (var cue in library.Transcript(Selected.Id)) rows.Add(cue);
            Refresh();
        };
        transcript.ItemsSource = this.rows;
        transcript.IsItemClickEnabled = true;
        transcript.ItemClick += (_, e) => { if (e.ClickedItem is Cue cue) Play(cue.Time); };
        play.Click += (_, _) => { if (output != null) StopPlayback(); else Play(0); };
        timer.Tick += (_, _) => Refresh();
        AppWindow.Closing += async (_, e) =>
        {
            if (active == null && !stopping) return;
            e.Cancel = true;
            quitting = true;
            if (!stopping) await Toggle();
        };
        Closed += (_, _) => { desktop.Dispose(); StopPlayback(); library.Dispose(); };
        Load();
        Refresh();
    }

    void Load(string? id = null)
    {
        id ??= Selected?.Id;
        var items = library.Meetings(search.Text);
        meetings.ItemsSource = items;
        meetings.SelectedItem = items.FirstOrDefault(m => m.Id == id) ?? items.FirstOrDefault();
    }

    void Refresh()
    {
        UpdateOverlay();
        bool running = capture != null;
        record.IsEnabled = !stopping;
        record.Content = running ? "停止" : "开始录音";
        pause.IsEnabled = mute.IsEnabled = mark.IsEnabled = note.IsEnabled = running && !stopping;
        pause.Content = capture?.Paused == true ? "继续" : "暂停";
        mute.Content = capture?.Muted == true ? "开启麦克风" : "关闭麦克风";
        play.IsEnabled = Selected != null && Selected.Id != active?.Id;
        if (capture != null)
            status.Text = (capture.Paused ? "已暂停 · " : "正在录音 · ") + TimeSpan.FromSeconds(capture.Seconds).ToString(@"hh\:mm\:ss");
    }

    async Task Toggle()
    {
        if (stopping) return;
        if (active == null)
        {
            StopPlayback();
            recent.Clear();
            preview.Text = "";
            active = Meeting.New(DateTimeOffset.Now);
            var meeting = active;
            try
            {
                library.Save(meeting);
                var dir = AppContext.BaseDirectory;
                speech = new LocalSpeech(Path.Combine(dir, "agent-speech.exe"), Path.Combine(dir, "ggml-tiny.bin"),
                    (cue, final) => DispatcherQueue.TryEnqueue(() =>
                    {
                        if (final && cue.Text.Length > 0) SaveCue(meeting, cue);
                        if (active?.Id != meeting.Id || cue.Track == null) return;
                        if (cue.Text.Length > 0) recent[cue.Track] = cue;
                        else recent.Remove(cue.Track);
                        preview.Text = string.Join("\n", recent.Values.OrderBy(x => x.Time).Select(x => $"{x.Label}　{x.Text}"));
                        UpdateOverlay();
                    }), error => DispatcherQueue.TryEnqueue(() => preview.Text = "字幕不可用 · " + error));
                capture = new Capture(library.Folder(meeting.Id), speech.Submit,
                    error => DispatcherQueue.TryEnqueue(async () =>
                    {
                        if (active?.Id == meeting.Id && !stopping) await Toggle();
                        status.Text = error;
                    }));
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
                if (speech != null) await speech.Finish();
                if (Directory.Exists(library.Folder(meeting.Id)) && !AudioPart.Scan(library.Folder(meeting.Id)).Any()) library.RemoveEmpty(meeting.Id);
                active = null;
                status.Text = ex.Message;
                Refresh();
            }
            return;
        }
        stopping = true;
        timer.Stop();
        Refresh();
        status.Text = "保存中…";
        try
        {
            capture?.Dispose();
            if (speech != null) await speech.Finish();
            library.Save(active with { Finished = true, Duration = capture?.Seconds ?? 0 });
            status.Text = "已保存";
        }
        catch (Exception ex) { status.Text = ex.Message; }
        var id = active.Id;
        capture = null;
        speech = null;
        active = null;
        stopping = false;
        preview.Text = "";
        Load(id);
        Refresh();
        if (quitting) Close();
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
        var existing = rows.FirstOrDefault(c => c.Id == cue.Id);
        if (existing != null) rows[rows.IndexOf(existing)] = cue;
        else
        {
            int index = rows.Count;
            while (index > 0 && rows[index - 1].Time > cue.Time) index--;
            rows.Insert(index, cue);
            transcript.ScrollIntoView(cue);
        }
    }

    void StopPlayback()
    {
        output?.Dispose();
        output = null;
        play.Content = "回放";
    }

    void Play(double time)
    {
        if (Selected == null || Selected.Id == active?.Id) return;
        StopPlayback();
        try
        {
            var mix = new MeetingMix(library.Folder(Selected.Id), time);
            if (mix.Frames == 0) { status.Text = "没有可播放的音频"; return; }
            var player = new WasapiOut();
            output = player;
            player.Init(mix.ToWaveProvider());
            player.PlaybackStopped += (_, _) => DispatcherQueue.TryEnqueue(() =>
            {
                if (output == player) StopPlayback();
            });
            player.Play();
            play.Content = "停止播放";
        }
        catch (Exception ex) { StopPlayback(); status.Text = ex.Message; }
    }
}
