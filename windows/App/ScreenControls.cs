using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.Graphics.Capture;

namespace PersonalAgent;

sealed partial class MainWindow
{
    readonly Button screen = new() { Content = "录屏" };
    GraphicsCaptureItem? source;
    CancellationTokenSource? videoStop;
    Task? video;
    bool closingVideo;
    string videoError = "";

    void RefreshScreen()
    {
        screen.Visibility = capture != null ? Visibility.Visible : Visibility.Collapsed;
        screen.IsEnabled = capture is { Paused: false } && !closingVideo && !stopping;
        screen.Content = closingVideo ? "保存画面…" : source == null ? "录屏" : "停止录屏";
        if (closingVideo) pause.IsEnabled = false;
        if (capture != null)
        {
            if (source != null) status.Text += " · 录屏";
            if (videoError.Length > 0) status.Text += " · " + videoError;
        }
    }

    async Task ToggleScreen()
    {
        if (active == null || capture is not { Paused: false } || closingVideo || stopping || dialogOpen) return;
        if (source != null) { await CloseScreen(false); return; }
        var meeting = active;
        dialogOpen = true;
        try
        {
            if (!GraphicsCaptureSession.IsSupported()) throw new InvalidOperationException("当前系统不支持录屏。");
            var consent = new ContentDialog
            {
                XamlRoot = Content.XamlRoot, Title = "选择录屏范围",
                Content = "仅录制接下来选择的显示器或窗口。系统声音仍来自所有应用。关闭录屏后音频和字幕继续。",
                PrimaryButtonText = "选择显示器或窗口", CloseButtonText = "取消"
            };
            if (await consent.ShowAsync() != ContentDialogResult.Primary || active != meeting) return;
            var picker = new GraphicsCapturePicker();
            WinRT.Interop.InitializeWithWindow.Initialize(picker, WinRT.Interop.WindowNative.GetWindowHandle(this));
            var selection = await picker.PickSingleItemAsync();
            if (selection == null || active != meeting || stopping) return;
            source = selection;
            StartScreen();
        }
        catch (Exception ex) { videoError = ex.Message; }
        finally { dialogOpen = false; if (!closed) Refresh(); }
    }

    void StartScreen()
    {
        if (source == null || capture == null || active == null) return;
        videoError = "";
        var target = source;
        var audio = capture;
        var directory = library.Folder(active.Id);
        var cancel = videoStop = new();
        video = Run();

        async Task Run()
        {
            try { await Task.Run(() => ScreenCapture.Record(target, directory, () => audio.Seconds, cancel.Token)); }
            catch (Exception ex)
            {
                if (videoStop == cancel)
                {
                    source = null;
                    videoError = "录屏已停止 · " + ex.Message;
                    Refresh();
                }
            }
            finally { cancel.Dispose(); if (videoStop == cancel) videoStop = null; }
        }
    }

    async Task CloseScreen(bool keepSource)
    {
        if (!keepSource) source = null;
        if (video == null) return;
        closingVideo = true;
        videoStop?.Cancel();
        Refresh();
        await video;
        video = null;
        closingVideo = false;
        Refresh();
    }

    async Task PauseAll()
    {
        if (capture == null || closingVideo) return;
        capture.Pause();
        if (capture.Paused) await CloseScreen(true);
        else StartScreen();
    }
}
