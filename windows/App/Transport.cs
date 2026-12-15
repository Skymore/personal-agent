using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using NAudio.Wave;
using PersonalAgent.Core;
using Cue = PersonalAgent.Core.Cue;

namespace PersonalAgent;

sealed partial class MainWindow
{
    readonly Slider seek = new() { Minimum = 0, StepFrequency = 0.1, IsThumbToolTipEnabled = false };
    readonly TextBlock position = new() { VerticalAlignment = VerticalAlignment.Center };
    readonly ToggleButton follow = new() { IsChecked = true };
    readonly DispatcherTimer playClock = new() { Interval = TimeSpan.FromMilliseconds(200) };
    readonly DispatcherTimer seekDelay = new() { Interval = TimeSpan.FromMilliseconds(160) };
    readonly Grid transport = new() { ColumnSpacing = 12 };
    readonly ComboBox trackPicker = new();
    string? Solo => trackPicker.SelectedIndex switch { 1 => "mic", 2 => "system", _ => null };
    MeetingMix? playback;
    WasapiOut? output;
    double playbackStart;
    bool movingSlider;

    void InstallPlayback()
    {
        transport.ColumnDefinitions.Add(new());
        transport.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        transport.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        Grid.SetColumn(position, 1);
        Grid.SetColumn(trackPicker, 2);
        transport.Children.Add(trackPicker);
        interfaceChanged += () =>
        {
            var index = Math.Max(0, trackPicker.SelectedIndex);
            trackPicker.ItemsSource = new[] { Ui.T("混合", "Mix"), Ui.T("麦克风", "Microphone"), Ui.T("系统声音", "System Audio") };
            trackPicker.SelectedIndex = index;
            AutomationProperties.SetName(trackPicker, Ui.T("回放音轨", "Playback Track"));
            ToolTipService.SetToolTip(trackPicker, Ui.T("仅切换回放音轨，导出仍为混合声音", "Exports always include both audio tracks."));
            AutomationProperties.SetName(seek, Ui.T("回放位置", "Playback Position"));
            play.Content = output == null ? Ui.T("回放", "Play") : output.PlaybackState == PlaybackState.Playing
                ? Ui.T("暂停播放", "Pause Playback") : Ui.T("继续播放", "Resume Playback");
        };
        trackPicker.SelectionChanged += (_, _) => { if (playback != null) playback.Solo = Solo; };
        transport.Children.Add(seek);
        transport.Children.Add(position);
        play.Click += (_, _) =>
        {
            if (output == null) Play(seek.Value >= seek.Maximum ? 0 : seek.Value);
            else if (output.PlaybackState == PlaybackState.Playing)
            {
                output.Pause();
                moviePlayer?.Pause();
                playClock.Stop();
                play.Content = Ui.T("继续播放", "Resume Playback");
            }
            else
            {
                output.Play();
                moviePlayer?.Play();
                playClock.Start();
                play.Content = Ui.T("暂停播放", "Pause Playback");
            }
        };
        seek.ValueChanged += (_, _) =>
        {
            if (movingSlider || active != null) return;
            playClock.Stop();
            seekDelay.Stop();
            DisplayPosition(seek.Value);
            seekDelay.Start();
        };
        seekDelay.Tick += (_, _) =>
        {
            seekDelay.Stop();
            if (output?.PlaybackState == PlaybackState.Playing) Play(seek.Value);
            else { StopPlayback(); SyncPicture(true); }
        };
        playClock.Tick += (_, _) =>
        {
            if (output == null) return;
            try
            {
                var bytesPerSecond = output.OutputWaveFormat.AverageBytesPerSecond;
                DisplayPosition(playbackStart + output.GetPosition() / (double)bytesPerSecond);
                SyncPicture(false);
            }
            catch (Exception ex) { StopPlayback(); status.Text = ex.Message; }
        };
        transcript.ItemClick += (_, e) =>
        {
            if (active != null || e.ClickedItem is not Cue cue) return;
            follow.IsChecked = true;
            Play(cue.Time);
        };
        follow.Checked += (_, _) =>
        {
            if (active?.Id == Selected?.Id && rows.Count > 0) transcript.ScrollIntoView(rows[^1]);
            else if (transcript.SelectedItem != null) transcript.ScrollIntoView(transcript.SelectedItem);
        };
        transcript.AddHandler(UIElement.PointerWheelChangedEvent, new Microsoft.UI.Xaml.Input.PointerEventHandler(
            (_, _) => follow.IsChecked = false), true);
    }

    void ResetPlayback()
    {
        StopPlayback();
        ClosePicture();
        trackPicker.SelectedIndex = 0;
        follow.IsChecked = true;
        movingSlider = true;
        seek.Maximum = Math.Max(0.1, Selected?.Duration ?? 0);
        movingSlider = false;
        DisplayPosition(0);
    }

    void DisplayPosition(double time)
    {
        movingSlider = true;
        seek.Value = Math.Clamp(time, 0, seek.Maximum);
        movingSlider = false;
        position.Text = $"{TimeSpan.FromSeconds(seek.Value):hh\\:mm\\:ss} / {TimeSpan.FromSeconds(seek.Maximum):hh\\:mm\\:ss}";
        if (hits.Count > 0 && follow.IsChecked != true) return;
        var current = rows.Playing(time);
        if (Equals(transcript.SelectedItem, current)) return;
        transcript.SelectedItem = current;
        if (current != null && follow.IsChecked == true) transcript.ScrollIntoView(current);
    }

    void StopPlayback()
    {
        playClock.Stop();
        seekDelay.Stop();
        moviePlayer?.Pause();
        output?.Dispose();
        output = null;
        playback = null;
        play.Content = Ui.T("回放", "Play");
    }

    void Play(double time)
    {
        if (Selected == null || active != null || !HasMedia) return;
        StopPlayback();
        try
        {
            var player = new WasapiOut();
            output = player;
            var mix = new MeetingMix(media.Clips, time, media.Duration, media.Video,
                () => DispatcherQueue.TryEnqueue(() =>
                {
                    if (output == player) status.Text = Ui.T("回放已跳过无法读取的音频分段，保留原时间位置。", "Skipped unreadable audio segments. Timestamps are unchanged.");
                }));
            if (mix.Frames == 0) { StopPlayback(); status.Text = Ui.T("没有可播放的音视频", "No playable audio or video"); return; }
            playback = mix;
            mix.Solo = Solo;
            player.Init(mix.ToWaveProvider());
            player.PlaybackStopped += (_, e) => DispatcherQueue.TryEnqueue(() =>
            {
                if (output != player) return;
                StopPlayback();
                DisplayPosition(0);
                SyncPicture(true);
                if (e.Exception != null) status.Text = e.Exception.Message;
            });
            playbackStart = time;
            DisplayPosition(time);
            player.Play();
            if (media.Video) OpenPicture(Selected.Id, mix.Frames / (double)AudioSession.Rate);
            playClock.Start();
            play.Content = Ui.T("暂停播放", "Pause Playback");
        }
        catch (Exception ex) { StopPlayback(); status.Text = ex.Message; }
    }
}
