using PersonalAgent.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.Media.Core;
using Windows.Media.Playback;

namespace PersonalAgent;

sealed partial class MainWindow
{
    readonly MediaPlayerElement picture = new()
    {
        Height = 190, Visibility = Visibility.Collapsed, AreTransportControlsEnabled = false
    };
    MediaPlayer? moviePlayer;
    MediaSource? movieSource;
    string? movieId;
    bool movieReady;

    async void OpenPicture(string id, double duration)
    {
        if (id == movieId)
        {
            SyncPicture(true);
            if (movieReady) moviePlayer?.Play();
            return;
        }
        movieId = id;
        try
        {
            string folder = library.Folder(id);
            int skipped = 0;
            var (timeline, width, height) = await Task.Run(() =>
                ScreenMovie.Timeline(folder, TimeSpan.FromSeconds(duration), () => skipped++));
            if (movieId != id || closed) return;
            if (skipped > 0) status.Text = Ui.T($"回放已跳过 {skipped} 个无法读取的录屏分段。", $"Skipped unreadable screen segments ({skipped}).");
            if (width == 0) return;
            var player = moviePlayer = new MediaPlayer { IsMuted = true, AutoPlay = false };
            player.CommandManager.IsEnabled = false;
            player.MediaOpened += (_, _) => DispatcherQueue.TryEnqueue(() =>
            {
                if (moviePlayer != player) return;
                movieReady = true;
                SyncPicture(true);
                if (output?.PlaybackState == NAudio.Wave.PlaybackState.Playing) player.Play();
            });
            player.MediaFailed += (_, args) => DispatcherQueue.TryEnqueue(() =>
            {
                if (moviePlayer != player) return;
                ClosePicture();
                status.Text = Ui.T("无法播放画面 · ", "Video playback failed · ") + args.ErrorMessage;
            });
            movieSource = MediaSource.CreateFromMediaStreamSource(timeline.GeneratePreviewMediaStreamSource((int)width, (int)height));
            picture.SetMediaPlayer(player);
            picture.Visibility = Visibility.Visible;
            player.Source = movieSource;
        }
        catch (Exception ex)
        {
            if (movieId != id || closed) return;
            ClosePicture();
            status.Text = Ui.T("无法加载画面 · ", "Video loading failed · ") + ex.Message;
        }
    }

    // The independent WASAPI mix remains the master clock, including black video ranges.
    void SyncPicture(bool seekNow)
    {
        if (!movieReady || moviePlayer == null) return;
        var session = moviePlayer.PlaybackSession;
        if (seekNow || Math.Abs(session.Position.TotalSeconds - seek.Value) > 0.3)
            session.Position = TimeSpan.FromSeconds(seek.Value);
    }

    void ClosePicture()
    {
        movieId = null;
        movieReady = false;
        if (moviePlayer == null) return;
        picture.Visibility = Visibility.Collapsed;
        picture.SetMediaPlayer(null);
        moviePlayer.Dispose();
        moviePlayer = null;
        movieSource?.Dispose();
        movieSource = null;
    }
}
