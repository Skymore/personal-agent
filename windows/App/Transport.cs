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
    readonly ToggleButton follow = new() { Content = "跟随播放", IsChecked = true };
    readonly DispatcherTimer playClock = new() { Interval = TimeSpan.FromMilliseconds(200) };
    readonly DispatcherTimer seekDelay = new() { Interval = TimeSpan.FromMilliseconds(160) };
    readonly Grid transport = new() { ColumnSpacing = 12 };
    WasapiOut? output;
    double playbackStart;
    bool movingSlider;

    void InstallPlayback()
    {
        transport.ColumnDefinitions.Add(new());
        transport.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        Grid.SetColumn(position, 1);
        transport.Children.Add(seek);
        transport.Children.Add(position);
        AutomationProperties.SetName(seek, "回放位置");
        play.Click += (_, _) =>
        {
            if (output == null) Play(seek.Value >= seek.Maximum ? 0 : seek.Value);
            else if (output.PlaybackState == PlaybackState.Playing)
            {
                output.Pause();
                moviePlayer?.Pause();
                playClock.Stop();
                play.Content = "继续播放";
            }
            else
            {
                output.Play();
                moviePlayer?.Play();
                playClock.Start();
                play.Content = "暂停播放";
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
        play.Content = "回放";
    }

    void Play(double time)
    {
        if (Selected == null || active != null || !HasMedia) return;
        StopPlayback();
        try
        {
            var player = new WasapiOut();
            output = player;
            var mix = new MeetingMix(library.Folder(Selected.Id), time, media.Duration, media.Video,
                () => DispatcherQueue.TryEnqueue(() =>
                {
                    if (output == player) status.Text = "回放已跳过无法读取的音频分段，保留原时间位置。";
                }));
            if (mix.Frames == 0) { StopPlayback(); status.Text = "没有可播放的音视频"; return; }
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
            play.Content = "暂停播放";
        }
        catch (Exception ex) { StopPlayback(); status.Text = ex.Message; }
    }
}
